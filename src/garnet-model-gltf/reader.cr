module Garnet::GLTF
  # Raised for malformed, unsupported or unresolvable glTF and GLB input.
  class Error < Garnet::Error
  end

  alias G = Garnet::Graphics
  alias M = Garnet::Math
  alias A = Garnet::Model

  # Reads a glTF 2.0 JSON or GLB document from *source* into a model asset.
  #
  # Supply *resolve* for external dependencies and *decoder* for encoded image
  # data. Unsupported required extensions raise `Error`.
  #
  # *mipmaps* enables GPU/CPU mipmap chains on decoded PBR textures (default
  # `true`). *max_texture_size* (`> 0`) downscales textures on demand during
  # decode without modifying files on disk (normal maps are re-normalized).
  # *generate_lods* automatically generates UV-seam-safe QEM LOD chains for
  # static primitives that do not already carry pre-cooked `garnet_lods`.
  # *texture_source* substitutes a cooked source for an embedded or external
  # image before the decoder sees it. Use a separate cache for each resolver.
  def self.load(source : Content::Source, *, resolve : Proc(String, Content::Source)? = nil,
                decoder : G::ImageDecoder? = nil, morph_weights : Indexable(Float32)? = nil,
                mipmaps : Bool = true, max_texture_size : Int32 = 0,
                generate_lods : Bool = false,
                lod_settings : A::LODSettings = A::LODSettings.new,
                texture_cache : Hash(String, G::Texture)? = nil,
                texture_cache_lock : Mutex? = nil,
                texture_source : Proc(Content::Source, Content::Source)? = nil) : A::Asset
    encoded = source.open { |io| io.getb_to_end }
    asset = Reader.new(encoded, resolve, decoder, morph_weights.try(&.to_a),
      mipmaps: mipmaps, max_texture_size: max_texture_size,
      texture_cache: texture_cache, texture_cache_lock: texture_cache_lock,
      file_source: source.as?(Content::FileSource), texture_source: texture_source).load
    generate_lods ? asset.with_lods(lod_settings) : asset
  rescue error : ArgumentError | JSON::ParseException | TypeCastError | IndexError | KeyError | OverflowError
    raise Error.new("Invalid glTF asset: #{error.message}", cause: error)
  end

  # glTF defines the color interpretation by material slot, not by file.
  private class MapImageDecoder < G::ImageDecoder
    def initialize(@decoder : G::ImageDecoder, @space : G::ColorSpace)
    end

    def info(io : IO) : G::ImageInfo
      data = @decoder.info(io)
      G::ImageInfo.new(data.width, data.height, data.row_stride, @space, data.alpha_mode, format: data.format)
    end

    def describe(io : IO) : Tuple(G::ImageInfo, G::TextureLayout?)
      data, layout = @decoder.describe(io)
      {G::ImageInfo.new(data.width, data.height, data.row_stride, @space, data.alpha_mode, format: data.format), layout}
    end

    def texture_data(io : IO) : G::TextureData?
      data = @decoder.texture_data(io) || return
      return data if data.color_space == @space
      G::TextureData.new(data.format, data.width, data.height, data.levels,
        color_space: @space, alpha_mode: data.alpha_mode)
    end

    def decode(io : IO) : G::Image
      data = @decoder.decode(io)
      G::Image.new(data.width, data.height, data.pixels, data.row_stride, @space, data.alpha_mode)
    end
  end

  private class DeferredImage < Content::Source
    @lock = Mutex.new
    @source : Content::Source?

    def initialize(@uri : String, @resolve : Proc(String, Content::Source)?)
    end

    def resolved_source : Content::Source
      @lock.synchronize do
        @source ||= begin
          resolve = @resolve || raise Error.new("External glTF image requires a dependency resolver")
          resolve.call(@uri)
        end
      end
    end

    def open : IO
      resolved_source.open
    end
  end

  private class Reader
    private LE         = IO::ByteFormat::LittleEndian
    private JSON_CHUNK = 0x4e4f534a_u32
    private BIN_CHUNK  = 0x004e4942_u32

    @binary : Bytes?
    @bin_file_offset : Int64? = nil
    @file_source : Content::FileSource? = nil
    @buffers = [] of Bytes
    @textures = {} of Int32 => G::Texture
    @optional_images = {} of Int32 => Content::Source
    @material_maps = {} of Tuple(Content::Source, G::ColorSpace, Bool) => G::Texture
    @materials = {} of Int32 => Tuple(G::Material3D, A::SurfaceInputs)
    @warnings = Set(String).new

    def initialize(encoded : Bytes, @resolve : Proc(String, Content::Source)?, @decoder : G::ImageDecoder?,
                   @morph_weights : Array(Float32)?, *, @mipmaps : Bool = true, @max_texture_size : Int32 = 0,
                   @texture_cache : Hash(String, G::Texture)? = nil, @texture_cache_lock : Mutex? = nil,
                   @file_source : Content::FileSource? = nil,
                   @texture_source : Proc(Content::Source, Content::Source)? = nil)
      json = encoded
      if encoded.size >= 4 && encoded[0, 4] == "glTF".to_slice
        json, @binary, @bin_file_offset = split_glb(encoded)
      end
      @document = JSON.parse(String.new(json))
      raise Error.new("Expected glTF asset version 2.0") unless @document["asset"]["version"].as_s == "2.0"
      list("extensionsRequired").each do |extension|
        raise Error.new("Unsupported required glTF extension #{extension}") unless {"KHR_materials_unlit", "KHR_materials_emissive_strength"}.includes?(extension.as_s)
      end
    end

    def load : A::Asset
      @buffers = list("buffers").map_with_index do |entry, index|
        if uri = entry["uri"]?
          data = resolve_uri(uri.as_s).open { |io| io.getb_to_end }
        else
          raise Error.new("A URI-less buffer must be the GLB BIN chunk") unless index == 0
          data = @binary || raise Error.new("GLB buffer has no BIN chunk")
        end
        length = count(entry["byteLength"])
        raise Error.new("Buffer is shorter than its declared size") if length > data.size
        data[0, length]
      end
      meshes = list("meshes")
      baked = {} of Int32 => Array(A::Primitive)
      original = list("nodes")
      parents, children, order = hierarchy(original)
      remap = Array(Int32).new(order.size, -1)
      order.each_with_index { |id, index| remap[id] = index }
      selected = scene_nodes(children, parents)
      nodes = order.map do |id|
        node = original[id]
        mesh_id = node["mesh"]?.try { |ref| count(ref) }
        primitives = if mesh_id && selected.includes?(id)
                       if (weights = node["weights"]?) && !@morph_weights
                         mesh(meshes[mesh_id], weights.as_a.map(&.as_f.to_f32))
                       else
                         baked[mesh_id] ||= mesh(meshes[mesh_id])
                       end
                     else
                       [] of A::Primitive
                     end
        skin = node["skin"]?.try { |ref| count(ref) }
        parent = parents[id].try { |p| remap[p] }
        A::Node.new(node["name"]?.try(&.as_s), parent, primitives, transform: transform(node), skin: skin)
      end
      skins = list("skins").map do |entry|
        joints = entry["joints"].as_a.map { |ref| remap[count(ref)] }
        inverse = if accessor = entry["inverseBindMatrices"]?
                    floats(accessor, 16).each_slice(16).map { |values| matrix(values) }.to_a
                  else
                    Array(M::Mat4).new(joints.size, M::Mat4.identity)
                  end
        A::Skin.new(joints, inverse)
      end
      clips = list("animations").map { |entry| animation(entry, remap, nodes) }
      A::Asset.new(nodes, skins, clips, warnings: @warnings.to_a)
    end

    private def split_glb(bytes : Bytes) : Tuple(Bytes, Bytes?, Int64?)
      unless bytes.size >= 20 && LE.decode(UInt32, bytes[4, 4]) == 2 && LE.decode(UInt32, bytes[8, 4]) == bytes.size
        raise Error.new("Invalid GLB 2.0 header")
      end
      offset = 12_i64
      json = bin = nil
      bin_offset : Int64? = nil
      while offset < bytes.size
        raise Error.new("Truncated GLB chunk header") if offset + 8 > bytes.size
        length = LE.decode(UInt32, bytes[offset, 4]).to_i64
        kind = LE.decode(UInt32, bytes[offset + 4, 4])
        raise Error.new("Invalid GLB chunk extent") if length % 4 != 0 || offset + 8 + length > bytes.size
        raise Error.new("GLB's opening chunk must be JSON") if offset == 12 && kind != JSON_CHUNK
        data = bytes[offset + 8, length]
        case kind
        when JSON_CHUNK
          raise Error.new("Duplicate GLB JSON chunk") if json
          json = data
        when BIN_CHUNK
          raise Error.new("Duplicate GLB BIN chunk") if bin
          bin = data
          bin_offset = offset + 8
        end
        offset += 8 + length
      end
      {json || raise(Error.new("Missing GLB JSON chunk")), bin, bin_offset}
    end

    private def list(name : String) : Array(JSON::Any)
      @document[name]?.try(&.as_a) || [] of JSON::Any
    end

    private def count(value : JSON::Any) : Int32
      n = value.as_i
      raise Error.new("Negative glTF index or count") if n < 0
      n
    end

    private def resolve_uri(uri : String) : Content::Source
      if uri.starts_with?("data:")
        meta, data = uri.split(',', limit: 2)
        raise Error.new("Expected a base64 glTF data URI") unless meta.ends_with?(";base64")
        return Content::MemorySource.new(Base64.decode(data))
      end
      callback = @resolve || raise Error.new("External glTF URI requires a dependency resolver")
      callback.call(URI.decode(uri))
    end

    private def view(ref : JSON::Any) : Tuple(Bytes, Int32?)
      descriptor = list("bufferViews")[count(ref)]
      buffer = @buffers[count(descriptor["buffer"])]
      offset = descriptor["byteOffset"]?.try { |value| count(value) } || 0
      length = count(descriptor["byteLength"])
      raise Error.new("Buffer view exceeds the declared buffer") if offset.to_i64 + length > buffer.size
      {buffer[offset, length], descriptor["byteStride"]?.try { |value| count(value) }}
    end

    private def component_bytes(type : Int32) : Int32
      case type
      when 5120, 5121 then 1
      when 5122, 5123 then 2
      when 5125, 5126 then 4
      else                 raise Error.new("Unsupported accessor component type #{type}")
      end
    end

    private def each_element(ref, arity : Int32, &block : Bytes?, Int32, Int32, Bool ->) : Nil
      accessor = list("accessors")[count(ref)]
      dims = {"SCALAR" => 1, "VEC2" => 2, "VEC3" => 3, "VEC4" => 4, "MAT4" => 16}[accessor["type"].as_s]?
      raise Error.new("Unexpected accessor dimensions") unless dims == arity
      type = count(accessor["componentType"])
      size = arity * component_bytes(type)
      length = count(accessor["count"])
      raise Error.new("Invalid or oversized accessor count") unless length > 0 && length.to_i64 * size <= Int32::MAX
      normalized = accessor["normalized"]?.try(&.as_bool) || false
      source = nil.as(Bytes?)
      stride = size
      if ref = accessor["bufferView"]?
        data, view_stride = view(ref)
        source = data
        stride = view_stride || size
      end
      offset = accessor["byteOffset"]?.try { |value| count(value) } || 0
      if source && (stride < size || offset.to_i64 + (length - 1).to_i64 * stride + size > source.size)
        raise Error.new("Accessor exceeds its buffer view")
      end

      patches = {} of Int32 => Bytes
      if sparse = accessor["sparse"]?
        patch_count = count(sparse["count"])
        indices, ix_stride = view(sparse["indices"]["bufferView"])
        values, value_stride = view(sparse["values"]["bufferView"])
        raise Error.new("Sparse accessor views cannot be strided") if ix_stride || value_stride
        index_type = count(sparse["indices"]["componentType"])
        index_size = component_bytes(index_type)
        ix_offset = sparse["indices"]["byteOffset"]?.try { |value| count(value) } || 0
        val_offset = sparse["values"]["byteOffset"]?.try { |value| count(value) } || 0
        unless patch_count <= length && ix_offset.to_i64 + patch_count.to_i64 * index_size <= indices.size &&
               val_offset.to_i64 + patch_count.to_i64 * size <= values.size
          raise Error.new("Sparse accessor exceeds its buffer view")
        end
        previous = -1
        patch_count.times do |slot|
          index = unsigned(indices[ix_offset + slot * index_size, index_size], index_type)
          raise Error.new("Sparse accessor indices must increase within range") unless index > previous && index < length
          patches[index.to_i] = values[val_offset + slot * size, size]
          previous = index.to_i
        end
      end
      length.times do |i|
        data = patches[i]? || source.try { |bytes| bytes[offset + i * stride, size] }
        yield data, type, size // arity, normalized
      end
    end

    private def unsigned(bytes : Bytes, type : Int32) : UInt32
      case type
      when 5121 then bytes[0].to_u32
      when 5123 then LE.decode(UInt16, bytes).to_u32
      when 5125 then LE.decode(UInt32, bytes)
      else           raise Error.new("Expected unsigned accessor components")
      end
    end

    private def floats(ref, arity : Int32) : Array(Float32)
      result = [] of Float32
      each_element(ref, arity) do |data, type, size, normalized|
        raise Error.new("Expected floating-point or normalized accessor") unless type == 5126 || normalized
        arity.times do |component|
          bytes = data.try { |element| element[component * size, size] }
          result << (bytes ? float(bytes, type) : 0_f32)
        end
      end
      raise Error.new("Accessor contains a nonfinite value") unless result.all?(&.finite?)
      result
    end

    private def float(bytes : Bytes, type : Int32) : Float32
      case type
      when 5120 then {bytes[0].unsafe_as(Int8).to_f32 / 127_f32, -1_f32}.max
      when 5121 then bytes[0].to_f32 / 255_f32
      when 5122 then {LE.decode(Int16, bytes).to_f32 / 32767_f32, -1_f32}.max
      when 5123 then LE.decode(UInt16, bytes).to_f32 / 65535_f32
      when 5126 then LE.decode(Float32, bytes)
      else           raise Error.new("Unsupported floating-point accessor components")
      end
    end

    private def uints(ref, arity : Int32) : Array(UInt32)
      result = [] of UInt32
      each_element(ref, arity) do |data, type, size, normalized|
        raise Error.new("Expected unnormalized unsigned accessor") if normalized || !{5121, 5123, 5125}.includes?(type)
        arity.times do |component|
          result << (data ? unsigned(data[component * size, size], type) : 0_u32)
        end
      end
      result
    end
  end
end
