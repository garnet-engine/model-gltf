module Garnet::GLTF
  private class Reader
    private def hierarchy(nodes : Array(JSON::Any))
      parents = Array(Int32?).new(nodes.size, nil)
      children = nodes.map do |node|
        (node["children"]?.try(&.as_a) || [] of JSON::Any).map { |value| count(value) }
      end
      children.each_with_index do |refs, parent|
        refs.each do |child|
          raise Error.new("Invalid model child or multiple parents") if child >= nodes.size || parents[child]
          parents[child] = parent
        end
      end
      order = nodes.size.times.select { |i| parents[i].nil? }.to_a
      cursor = 0
      while cursor < order.size
        order.concat(children[order[cursor]])
        cursor += 1
      end
      raise Error.new("Model hierarchy cycle") unless order.size == nodes.size
      {parents, children, order}
    end

    private def scene_nodes(children : Array(Array(Int32)), parents : Array(Int32?)) : Set(Int32)
      scenes = list("scenes")
      roots = if scenes.empty?
                parents.size.times.select { |i| parents[i].nil? }.to_a
              else
                index = @document["scene"]?.try { |value| count(value) } || 0
                scenes[index]["nodes"]?.try(&.as_a).try &.map { |value| count(value) } || [] of Int32
              end
      selected = Set(Int32).new
      stack = roots.dup
      until stack.empty?
        node = stack.pop
        next unless selected.add?(node)
        stack.concat(children[node])
      end
      selected
    end

    private def transform(value : JSON::Any) : M::Transform3D | M::Mat4
      if raw = value["matrix"]?
        matrix(raw.as_a.map(&.as_f.to_f32))
      else
        location = value["translation"]?.try { |raw| components(raw, 3) } || [0_f32, 0_f32, 0_f32]
        scale = value["scale"]?.try { |raw| components(raw, 3) } || [1_f32, 1_f32, 1_f32]
        rotation = value["rotation"]?.try { |raw| components(raw, 4) } || [0_f32, 0_f32, 0_f32, 1_f32]
        M::Transform3D.new(vector(location), quaternion(rotation), vector(scale))
      end
    end

    private def vector(values : Indexable(Float32)) : M::Vec3
      M::Vec3.new(values[0], values[1], values[2])
    end

    private def quaternion(values : Indexable(Float32)) : M::Quaternion
      M::Quaternion.new(values[0], values[1], values[2], values[3])
    end

    private def matrix(elements : Indexable(Float32)) : M::Mat4
      raise Error.new("Expected a 4x4 glTF matrix") unless elements.size == 16
      M::Mat4.new { |i| elements[i] }
    end

    private def components(value : JSON::Any, size : Int32) : Array(Float32)
      result = value.as_a.map(&.as_f.to_f32)
      raise Error.new("Expected #{size} finite numeric components") unless result.size == size && result.all?(&.finite?)
      result
    end

    private def mesh(entry : JSON::Any, instance_weights : Array(Float32)? = nil) : Array(A::Primitive)
      name = entry["name"]?.try(&.as_s)
      authored = entry["weights"]?.try { |values| values.as_a.map(&.as_f.to_f32) }
      entry["primitives"].as_a.map do |primitive|
        mode = primitive["mode"]?.try(&.as_i) || 4
        raise Error.new("Only glTF triangle primitives are supported") unless mode == 4
        attrs = primitive["attributes"]
        joints = attrs["JOINTS_0"]?
        weights = attrs["WEIGHTS_0"]?
        if joints.nil? != weights.nil?
          raise Error.new("glTF skinning needs both JOINTS_0 and WEIGHTS_0")
        end
        binding = A::Weights.new(uints(joints, 4), floats(weights, 4)) if joints && weights
        @warnings.add("Extra joint weights past WEIGHTS_0 are outside the material profile") if attrs["WEIGHTS_1"]?
        @warnings.add("Vertex colour sets past COLOR_0 are skipped") if attrs["COLOR_1"]?
        geometry = build_mesh_geometry(attrs, primitive["indices"]?)
        style, surface_inputs = if reference = primitive["material"]?
                                  id = count(reference)
                                  @materials[id] ||= material(list("materials")[id])
                                else
                                  {G::Material3D.new(double_sided: false, physical: G::PhysicalMaterial3D.new(metallic: 1_f32, roughness: 1_f32)), nil}
                                end
        raise Error.new("Textured glTF primitive requires TEXCOORD_0") if (style.texture || style.physical_maps.any? { |map| !map.nil? }) && !attrs["TEXCOORD_0"]?
        morph = primitive["targets"]?.try do |targets|
          deltas = targets.as_a.map do |target|
            @warnings.add("Morph tangents are outside the material profile") if target["TANGENT"]?
            pos = target["POSITION"]?.try { |ref| G::Stream(Float32).new(floats(ref, 3)) }
            normal = target["NORMAL"]?.try { |ref| G::Stream(Float32).new(floats(ref, 3)) }
            A::MorphTarget.new(pos, normal)
          end
          A::MorphSet.new(geometry, deltas, @morph_weights || instance_weights || authored || [] of Float32)
        end
        base_mesh = morph.try(&.default_mesh) || geometry
        lods = read_cooked_lods(primitive, base_mesh)
        A::Primitive.new(base_mesh, style, name, binding, morph, surface_inputs, lods)
      end
    end

    private def build_mesh_geometry(attrs : JSON::Any, indices_ref : JSON::Any?) : G::Mesh3D
      positions = floats(attrs["POSITION"], 3)
      normals = attrs["NORMAL"]?.try { |ref| floats(ref, 3) }
      uv = attrs["TEXCOORD_0"]?.try { |ref| floats(ref, 2) }
      extra_uvs = extra_uv_sets(attrs)
      indices = if accessor = indices_ref
                  uints(accessor, 1)
                else
                  Array(UInt32).new(positions.size // 3) { |i| i.to_u32 }
                end
      colors = attrs["COLOR_0"]?.try { |ref| vertex_colors(ref) }
      tangents = attrs["TANGENT"]?.try { |ref| floats(ref, 4) }
      G::Mesh3D.new(G::Stream(Float32).new(positions), G::Stream(UInt32).new(indices),
        uvs: uv.try { |values| G::Stream(Float32).new(values) }, normals: normals.try { |values| G::Stream(Float32).new(values) },
        colors: colors.try { |values| G::Stream(Float32).new(values) }, extra_uvs: extra_uvs,
        tangents: tangents.try { |values| G::Stream(Float32).new(values) })
    end

    private def read_cooked_lods(primitive : JSON::Any, base_mesh : G::Mesh3D) : Array(A::LODLevel)
      extras = primitive["extras"]?.try(&.as_h?) || return [] of A::LODLevel
      entries = extras["garnet_lods"]?.try(&.as_a?) || return [] of A::LODLevel
      return [] of A::LODLevel if entries.empty?

      lod0_frac = extras["garnet_lod0_screen_fraction"]?.try(&.as_f?.try(&.to_f32)) || 0.35_f32
      levels = [A::LODLevel.new(base_mesh, lod0_frac, 0_f32, 1_f32)]
      entries.each do |entry|
        obj = entry.as_h? || next
        attrs = obj["attributes"]? || next
        lod_mesh = build_mesh_geometry(attrs, obj["indices"]?)
        min_frac = obj["min_screen_fraction"]?.try { |v| v.as_f? || v.as_i64?.try(&.to_f) }.try(&.to_f32) || 0_f32
        err = obj["error"]?.try { |v| v.as_f? || v.as_i64?.try(&.to_f) }.try(&.to_f32) || 0_f32
        ratio = obj["ratio"]?.try { |v| v.as_f? || v.as_i64?.try(&.to_f) }.try(&.to_f32) || 0.5_f32
        levels << A::LODLevel.new(lod_mesh, min_frac, err, ratio)
      end
      levels.size > 1 ? levels : [] of A::LODLevel
    end

    # Reads TEXCOORD_1 onward into `Mesh3D#extra_uvs`, up to
    # `Mesh3D::MAX_UV_SETS` sets in all. glTF numbers sets consecutively from
    # TEXCOORD_0; sets past the limit are skipped with a warning.
    private def extra_uv_sets(attrs : JSON::Any) : Array(G::Stream(Float32))
      numbers = attrs.as_h.keys.compact_map { |key| key.lchop?("TEXCOORD_").try(&.to_i?) }.sort!
      unless numbers.each_with_index.all? { |number, index| number == index }
        raise Error.new("glTF TEXCOORD sets must be numbered consecutively from TEXCOORD_0")
      end
      if numbers.size > G::Mesh3D::MAX_UV_SETS
        @warnings.add("UV sets past TEXCOORD_#{G::Mesh3D::MAX_UV_SETS - 1} are skipped")
      end
      (1...::Math.min(numbers.size, G::Mesh3D::MAX_UV_SETS)).map do |index|
        G::Stream(Float32).new(floats(attrs["TEXCOORD_#{index}"], 2))
      end
    end

    # Reads COLOR_0 (linear RGB or RGBA: float, or normalized unsigned byte
    # or short) as RGBA, with opaque alpha for RGB.
    private def vertex_colors(ref : JSON::Any) : Array(Float32)
      accessor = list("accessors")[count(ref)]
      arity = case accessor["type"].as_s
              when "VEC3" then 3
              when "VEC4" then 4
              else             raise Error.new("glTF COLOR_0 must be VEC3 or VEC4")
              end
      type = count(accessor["componentType"])
      unless type == 5126 || ({5121, 5123}.includes?(type) && accessor["normalized"]?.try(&.as_bool))
        raise Error.new("glTF COLOR_0 must be float or normalized unsigned byte or short")
      end
      values = floats(ref, arity)
      return values if arity == 4
      Array(Float32).new(values.size // 3 * 4) { |index| index % 4 == 3 ? 1_f32 : values[index // 4 * 3 + index % 4] }
    end

    private def material(entry : JSON::Any) : Tuple(G::Material3D, A::SurfaceInputs)
      pbr = entry["pbrMetallicRoughness"]?
      factor = pbr.try(&.["baseColorFactor"]?).try { |raw| components(raw, 4) } || [1_f32, 1_f32, 1_f32, 1_f32]
      tint = Garnet::Color.new(factor[0], factor[1], factor[2], factor[3])
      sampler = G::Sampler3D.new
      texture = nil
      uv_set = 0
      if descriptor = pbr.try(&.["baseColorTexture"]?)
        uv_set = descriptor["texCoord"]?.try(&.as_i) || 0
        unless 0 <= uv_set < G::Mesh3D::MAX_UV_SETS && !descriptor["extensions"]?
          raise Error.new("Only untransformed base textures on TEXCOORD_0 to TEXCOORD_#{G::Mesh3D::MAX_UV_SETS - 1} are supported")
        end
        resource = list("textures")[count(descriptor["index"])]
        sampler = resource["sampler"]?.try { |ref| filtering(list("samplers")[count(ref)]) } || default_sampler
        texture = load_texture(count(resource["source"]))
      end
      mode = case entry["alphaMode"]?.try(&.as_s) || "OPAQUE"
             when "OPAQUE" then G::Alpha3D::Opaque
             when "MASK"   then G::Alpha3D::Cutout
             when "BLEND"  then G::Alpha3D::Blend
             else               raise Error.new("Unknown glTF alphaMode")
             end
      normal = entry["normalTexture"]?
      occlusion = entry["occlusionTexture"]?
      factor = entry["emissiveFactor"]?.try { |value| components(value, 3) } || [0_f32, 0_f32, 0_f32]
      emission = entry["extensions"]?.try(&.["KHR_materials_emissive_strength"]?).try(&.["emissiveStrength"]?)
      extras = A::SurfaceInputs.new(
        name: entry["name"]?.try(&.as_s),
        metallic: material_number(pbr.try(&.["metallicFactor"]?), 0_f32..1_f32),
        roughness: material_number(pbr.try(&.["roughnessFactor"]?), 0_f32..1_f32),
        metallic_roughness_texture: texture_input(pbr.try(&.["metallicRoughnessTexture"]?)),
        normal_texture: texture_input(normal), normal_scale: material_number(normal.try(&.["scale"]?)),
        occlusion_texture: texture_input(occlusion), occlusion_strength: material_number(occlusion.try(&.["strength"]?), 0_f32..1_f32),
        emissive_texture: texture_input(entry["emissiveTexture"]?),
        emissive: Garnet::Color.new(factor[0], factor[1], factor[2], 1_f32),
        emissive_strength: material_number(emission, 0_f32..Float32::MAX))
      emission_color = extras.emissive
      strength = extras.emissive_strength
      physical = G::PhysicalMaterial3D.new(metallic: extras.metallic, roughness: extras.roughness,
        emission: Garnet::Color.new(emission_color.red * strength, emission_color.green * strength, emission_color.blue * strength, 1_f32),
        metallic_roughness_map: material_map(extras.metallic_roughness_texture, G::ColorSpace::Linear),
        normal_map: material_map(extras.normal_texture, G::ColorSpace::Linear, normal_map: true),
        occlusion_map: material_map(extras.occlusion_texture, G::ColorSpace::Linear),
        emissive_map: material_map(extras.emissive_texture, G::ColorSpace::SRGB),
        normal_scale: extras.normal_scale, occlusion_strength: extras.occlusion_strength)
      style = G::Material3D.new(tint, texture, sampler, mode, entry["alphaCutoff"]?.try(&.as_f.to_f32) || 0.5_f32,
        !!entry["extensions"]?.try(&.["KHR_materials_unlit"]?), entry["doubleSided"]?.try(&.as_bool) || false,
        physical: physical, uv_set: uv_set)
      {style, extras}
    end

    private def material_map(input : A::TextureInput?, space : G::ColorSpace, *, normal_map : Bool = false) : G::MaterialMap3D?
      return unless input && (decoder = @decoder)
      unless input.tex_coord < G::Mesh3D::MAX_UV_SETS && input.offset == {0_f32, 0_f32} && input.scale == {1_f32, 1_f32} && input.rotation == 0
        @warnings.add("Built-in physical maps require untransformed TEXCOORD_0 to TEXCOORD_#{G::Mesh3D::MAX_UV_SETS - 1}")
        return
      end
      texture = @material_maps[{input.source, space, normal_map}] ||= cached_texture(input.source, space, normal_map: normal_map) do
        effective = texture_decoder(decoder, space, normal_map: normal_map)
        G::Texture.load(texture_source(input.source), effective, mipmaps: @mipmaps)
      end
      # A lightmap-style occlusion texture on texCoord 1 samples UV set 1.
      G::MaterialMap3D.new(texture, input.sampler, uv_set: input.tex_coord)
    end

    private def texture_decoder(decoder : G::ImageDecoder, space : G::ColorSpace?, *, normal_map : Bool = false) : G::ImageDecoder
      if @max_texture_size > 0
        G::DownscalingImageDecoder.new(decoder, @max_texture_size, color_space: space, normal_map: normal_map)
      elsif space
        MapImageDecoder.new(decoder, space)
      else
        decoder
      end
    end

    private def material_number(value : JSON::Any?, range : Range(Float32, Float32)? = nil) : Float32
      number = value.try(&.as_f.to_f32) || 1_f32
      raise Error.new("Invalid glTF material factor") unless number.finite? && (!range || range.includes?(number))
      number
    end

    private def texture_input(descriptor : JSON::Any?) : A::TextureInput?
      return unless descriptor
      texture = list("textures")[count(descriptor["index"])]
      sampler = texture["sampler"]?.try { |ref| filtering(list("samplers")[count(ref)]) } || default_sampler
      transform = descriptor["extensions"]?.try(&.["KHR_texture_transform"]?)
      coord = transform.try(&.["texCoord"]?) || descriptor["texCoord"]?
      offset = transform.try(&.["offset"]?).try { |value| components(value, 2) } || [0_f32, 0_f32]
      scale = transform.try(&.["scale"]?).try { |value| components(value, 2) } || [1_f32, 1_f32]
      rotation = transform.try(&.["rotation"]?).try(&.as_f.to_f32) || 0_f32
      raise Error.new("Expected a finite texture rotation") unless rotation.finite?
      A::TextureInput.new(optional_image(count(texture["source"])), sampler, coord.try { |ref| count(ref) } || 0,
        {offset[0], offset[1]}, {scale[0], scale[1]}, rotation)
    end

    private def optional_image(index : Int32) : Content::Source
      @optional_images[index] ||= begin
        image = list("images")[index]
        if uri = image["uri"]?
          if uri.as_s.starts_with?("data:")
            resolve_uri(uri.as_s)
          else
            DeferredImage.new(URI.decode(uri.as_s), @resolve)
          end
        else
          buffer_view_source(image["bufferView"])
        end
      end
    end

    # Builds a `Content::Source` for an embedded image `bufferView`. When the
    # glTF came from a `FileSource` GLB, returns a `FileSliceSource` pointing
    # straight into the on-disk `.glb` instead of pinning megabytes of encoded
    # PNG bytes in RAM forever.
    private def buffer_view_source(ref : JSON::Any) : Content::Source
      descriptor = list("bufferViews")[count(ref)]
      buffer_index = count(descriptor["buffer"])
      offset = descriptor["byteOffset"]?.try { |value| count(value) } || 0
      length = count(descriptor["byteLength"])
      buffer = @buffers[buffer_index]
      raise Error.new("Buffer view exceeds the declared buffer") if offset.to_i64 + length > buffer.size
      if buffer_index == 0 && (file_src = @file_source) && (bin_off = @bin_file_offset)
        return Content::FileSliceSource.new(file_src, bin_off + offset.to_i64, length.to_i64)
      end
      Content::MemorySource.new(buffer[offset, length])
    end

    private def wrap(value) : G::Wrap3D
      case value.try(&.as_i) || 10497
      when 33071 then G::Wrap3D::Clamp
      when 33648 then G::Wrap3D::Mirror
      when 10497 then G::Wrap3D::Repeat
      else            raise Error.new("Unknown glTF sampler wrap")
      end
    end

    private def default_sampler : G::Sampler3D
      if @mipmaps
        G::Sampler3D.trilinear(G::Wrap3D::Repeat, G::Wrap3D::Repeat, anisotropy: 8)
      else
        G::Sampler3D.new(wrap_u: :repeat, wrap_v: :repeat)
      end
    end

    private def filtering(entry : JSON::Any) : G::Sampler3D
      mag = entry["magFilter"]?.try(&.as_i) == 9728 ? G::Filter::Nearest : G::Filter::Linear
      min_code = entry["minFilter"]?.try(&.as_i)
      min, mip = case min_code
                 when 9728 then {G::Filter::Nearest, G::MipFilter::None}
                 when 9729 then {G::Filter::Linear, G::MipFilter::None}
                 when 9984 then {G::Filter::Nearest, G::MipFilter::Nearest}
                 when 9985 then {G::Filter::Linear, G::MipFilter::Nearest}
                 when 9986 then {G::Filter::Nearest, G::MipFilter::Linear}
                 when 9987 then {G::Filter::Linear, G::MipFilter::Linear}
                 else
                   if @mipmaps && mag.linear?
                     {G::Filter::Linear, G::MipFilter::Linear}
                   else
                     {mag, G::MipFilter::None}
                   end
                 end
      mip = G::MipFilter::None unless @mipmaps
      aniso = (!mip.none? && min.linear?) ? 8 : 1
      G::Sampler3D.new(mag, wrap(entry["wrapS"]?), wrap(entry["wrapT"]?), min: min, mag: mag, mip: mip, anisotropy: aniso)
    end

    private def load_texture(index : Int32) : G::Texture
      @textures[index] ||= begin
        decoder = @decoder || raise Error.new("glTF textures require an image decoder")
        image = list("images")[index]
        source = if uri = image["uri"]?
                   resolve_uri(uri.as_s)
                 else
                   buffer_view_source(image["bufferView"])
                 end
        cached_texture(source, nil, normal_map: false) do
          effective = texture_decoder(decoder, nil, normal_map: false)
          G::Texture.load(texture_source(source), effective, mipmaps: @mipmaps)
        end
      end
    end

    private def texture_source(source : Content::Source) : Content::Source
      @texture_source.try(&.call(source)) || source
    end

    private def cached_texture(source : Content::Source, space : G::ColorSpace?, *, normal_map : Bool, & : -> G::Texture) : G::Texture
      cache = @texture_cache
      return yield unless cache
      resolved = source.is_a?(DeferredImage) ? source.resolved_source : source
      identity = if resolved.is_a?(Content::FileSource)
                   "file:#{File.expand_path(resolved.path)}"
                 elsif resolved.is_a?(Content::FileSliceSource)
                   "slice:#{resolved.path}@#{resolved.offset}:#{resolved.length}"
                 elsif resolved.is_a?(Content::PakSource)
                   # The archive already records the digest of each decoded
                   # entry. Cache hits must not read a large texture again.
                   "sha256:#{resolved.entry.sha256}"
                 else
                   "sha256:#{resolved.open { |io| Digest::SHA256.hexdigest(io) }}"
                 end
      key = "#{identity}|#{space || :default}|#{normal_map}|#{@mipmaps}|#{@max_texture_size}"
      if lock = @texture_cache_lock
        if hit = lock.synchronize { cache[key]? }
          return hit
        end
        created = yield
        lock.synchronize { cache[key] ||= created }
      else
        cache[key] ||= yield
      end
    end

    private def animation(entry : JSON::Any, remap : Array(Int32), nodes : Array(A::Node)) : A::Clip
      samplers = entry["samplers"].as_a
      channels = entry["channels"].as_a.compact_map do |channel|
        target = channel["target"]
        path = target["path"].as_s
        sampler = samplers[count(channel["sampler"])]
        interpolation = sampler["interpolation"]?.try(&.as_s) || "LINEAR"
        raise Error.new("Unknown glTF channel interpolation") unless {"LINEAR", "STEP", "CUBICSPLINE"}.includes?(interpolation)
        times = floats(sampler["input"], 1).map { |seconds| seconds.seconds }
        node = remap[count(target["node"])]
        output = sampler["output"]
        if path == "weights"
          next if nodes[node].primitives.empty?
          arity = nodes[node].primitives.first.morph.try(&.size) || raise Error.new("Morph animation requires mesh targets")
          next A::Channel.weights(node, times, floats(output, 1), arity, step: interpolation == "STEP", cubic: interpolation == "CUBICSPLINE")
        end
        if interpolation == "CUBICSPLINE"
          next case path
          when "translation" then A::Channel.cubic_translation(node, times, floats(output, 3))
          when "scale"       then A::Channel.cubic_scale(node, times, floats(output, 3))
          when "rotation"    then A::Channel.cubic_rotation(node, times, floats(output, 4))
          else                    raise Error.new("Unknown glTF animation target #{path}")
          end
        end
        step = interpolation == "STEP"
        case path
        when "translation" then A::Channel.translation(node, times, floats(output, 3).each_slice(3).map { |v| vector(v) }.to_a, step)
        when "scale"       then A::Channel.scale(node, times, floats(output, 3).each_slice(3).map { |v| vector(v) }.to_a, step)
        when "rotation"    then A::Channel.rotation(node, times, floats(output, 4).each_slice(4).map { |v| quaternion(v) }.to_a, step)
        else                    raise Error.new("Unknown glTF animation target #{path}")
        end
      end
      A::Clip.new(entry["name"]?.try(&.as_s), channels)
    end
  end
end
