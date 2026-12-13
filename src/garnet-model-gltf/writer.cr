require "json"

module Garnet::GLTF
  # Writes an array of `Garnet::Graphics::Draw3D` primitives to a standard
  # binary glTF 2.0 (`.glb`) stream.
  #
  # Preserves geometry (positions, normals, every UV set, vertex colors, uint32 indices),
  # per-draw transforms, material tint/roughness/metallic/emissive/alpha/doubleSided,
  # and optional external texture URIs (supplied via *texture_uris* mapping
  # `texture.object_id => relative_uri`).
  def self.write_glb(draws : Enumerable(G::Draw3D), io : IO, *,
                     texture_uris : Hash(G::Texture, String)? = nil) : Nil
    Writer.new(texture_uris).write(draws.to_a, io)
  end

  # :ditto:
  def self.write_glb(draws : Enumerable(G::Draw3D), path : String, *,
                     texture_uris : Hash(G::Texture, String)? = nil) : Nil
    Dir.mkdir_p(File.dirname(path))
    File.open(path, "wb") { |io| write_glb(draws, io, texture_uris: texture_uris) }
  end

  private class Writer
    private LE         = IO::ByteFormat::LittleEndian
    private JSON_CHUNK = 0x4e4f534a_u32
    private BIN_CHUNK  = 0x004e4942_u32

    @bin = IO::Memory.new
    @buffer_views = [] of JSON::Any
    @accessors = [] of JSON::Any
    @images = [] of JSON::Any
    @samplers = [] of JSON::Any
    @textures = [] of JSON::Any
    @materials = [] of JSON::Any
    @meshes = [] of JSON::Any
    @nodes = [] of JSON::Any
    @image_indices = {} of String => Int32
    @sampler_indices = {} of Tuple(Int32, Int32, Int32, Int32) => Int32
    @texture_indices = {} of Tuple(String, Int32) => Int32

    def initialize(@texture_uris : Hash(G::Texture, String)?)
    end

    def write(draws : Array(G::Draw3D), io : IO) : Nil
      root_children = [] of JSON::Any

      draws.each_with_index do |draw, idx|
        mesh = draw.mesh
        pos_acc = append_vec3_accessor(mesh.positions.to_a, compute_bounds: true)
        idx_acc = append_u32_accessor(mesh.indices.to_a)

        attrs = {"POSITION" => JSON::Any.new(pos_acc.to_i64)}
        if normals = mesh.normals
          attrs["NORMAL"] = JSON::Any.new(append_vec3_accessor(normals.to_a).to_i64)
        end
        if uvs = mesh.uvs
          attrs["TEXCOORD_0"] = JSON::Any.new(append_vec2_accessor(uvs.to_a).to_i64)
        end
        mesh.extra_uvs.each_with_index(1) do |set, index|
          attrs["TEXCOORD_#{index}"] = JSON::Any.new(append_vec2_accessor(set.to_a).to_i64)
        end
        if colors = mesh.colors
          attrs["COLOR_0"] = JSON::Any.new(append_vec4_accessor(colors.to_a).to_i64)
        end
        if tangents = mesh.tangents
          attrs["TANGENT"] = JSON::Any.new(append_vec4_accessor(tangents.to_a).to_i64)
        end

        mat_idx = append_material(draw.material)
        mesh_idx = @meshes.size
        @meshes << JSON::Any.new({
          "primitives" => JSON::Any.new([
            JSON::Any.new({
              "attributes" => JSON::Any.new(attrs),
              "indices"    => JSON::Any.new(idx_acc.to_i64),
              "material"   => JSON::Any.new(mat_idx.to_i64),
            }),
          ]),
        })

        node_obj = {
          "name" => JSON::Any.new("part_#{idx}"),
          "mesh" => JSON::Any.new(mesh_idx.to_i64),
        }
        if draw.transform != M::Mat4.identity
          node_obj["matrix"] = JSON::Any.new(draw.transform.to_a.map { |v| JSON::Any.new(v.to_f64) })
        end
        node_idx = @nodes.size
        @nodes << JSON::Any.new(node_obj)
        root_children << JSON::Any.new(node_idx.to_i64)
      end

      pad_bin!
      bin_bytes = @bin.to_slice

      doc = {
        "asset"       => JSON::Any.new({"version" => JSON::Any.new("2.0"), "generator" => JSON::Any.new("Garnet::GLTF")}),
        "scene"       => JSON::Any.new(0_i64),
        "scenes"      => JSON::Any.new([JSON::Any.new({"nodes" => JSON::Any.new(root_children)})]),
        "nodes"       => JSON::Any.new(@nodes),
        "meshes"      => JSON::Any.new(@meshes),
        "materials"   => JSON::Any.new(@materials),
        "accessors"   => JSON::Any.new(@accessors),
        "bufferViews" => JSON::Any.new(@buffer_views),
        "buffers"     => JSON::Any.new([JSON::Any.new({"byteLength" => JSON::Any.new(bin_bytes.size.to_i64)})]),
      }
      doc["images"] = JSON::Any.new(@images) unless @images.empty?
      doc["samplers"] = JSON::Any.new(@samplers) unless @samplers.empty?
      doc["textures"] = JSON::Any.new(@textures) unless @textures.empty?

      json_io = IO::Memory.new
      json_io << doc.to_json
      while json_io.size % 4 != 0
        json_io.write_byte(0x20_u8) # GLB JSON chunk pads with spaces
      end
      json_bytes = json_io.to_slice

      total_length = 12 + 8 + json_bytes.size + 8 + bin_bytes.size
      io.write("glTF".to_slice)
      io.write_bytes(2_u32, LE)
      io.write_bytes(total_length.to_u32, LE)

      io.write_bytes(json_bytes.size.to_u32, LE)
      io.write_bytes(JSON_CHUNK, LE)
      io.write(json_bytes)

      io.write_bytes(bin_bytes.size.to_u32, LE)
      io.write_bytes(BIN_CHUNK, LE)
      io.write(bin_bytes)
    end

    private def pad_bin! : Nil
      while @bin.size % 4 != 0
        @bin.write_byte(0_u8)
      end
    end

    private def append_view(bytes_start : Int32, bytes_len : Int32) : Int32
      idx = @buffer_views.size
      @buffer_views << JSON::Any.new({
        "buffer"     => JSON::Any.new(0_i64),
        "byteOffset" => JSON::Any.new(bytes_start.to_i64),
        "byteLength" => JSON::Any.new(bytes_len.to_i64),
      })
      idx
    end

    private def append_u32_accessor(values : Array(UInt32)) : Int32
      pad_bin!
      start = @bin.size
      values.each { |v| @bin.write_bytes(v, LE) }
      view = append_view(start, values.size * 4)
      idx = @accessors.size
      @accessors << JSON::Any.new({
        "bufferView"    => JSON::Any.new(view.to_i64),
        "componentType" => JSON::Any.new(5125_i64), # UNSIGNED_INT
        "count"         => JSON::Any.new(values.size.to_i64),
        "type"          => JSON::Any.new("SCALAR"),
      })
      idx
    end

    private def append_vec2_accessor(values : Array(Float32)) : Int32
      pad_bin!
      start = @bin.size
      values.each { |v| @bin.write_bytes(v, LE) }
      view = append_view(start, values.size * 4)
      idx = @accessors.size
      @accessors << JSON::Any.new({
        "bufferView"    => JSON::Any.new(view.to_i64),
        "componentType" => JSON::Any.new(5126_i64), # FLOAT
        "count"         => JSON::Any.new((values.size // 2).to_i64),
        "type"          => JSON::Any.new("VEC2"),
      })
      idx
    end

    private def append_vec3_accessor(values : Array(Float32), *, compute_bounds : Bool = false) : Int32
      pad_bin!
      start = @bin.size
      min_v = StaticArray[Float32::INFINITY, Float32::INFINITY, Float32::INFINITY]
      max_v = StaticArray[-Float32::INFINITY, -Float32::INFINITY, -Float32::INFINITY]
      values.each_with_index do |v, i|
        @bin.write_bytes(v, LE)
        if compute_bounds
          c = i % 3
          min_v[c] = v if v < min_v[c]
          max_v[c] = v if v > max_v[c]
        end
      end
      view = append_view(start, values.size * 4)
      obj = {
        "bufferView"    => JSON::Any.new(view.to_i64),
        "componentType" => JSON::Any.new(5126_i64),
        "count"         => JSON::Any.new((values.size // 3).to_i64),
        "type"          => JSON::Any.new("VEC3"),
      }
      if compute_bounds
        obj["min"] = JSON::Any.new(min_v.map { |v| JSON::Any.new(v.to_f64) }.to_a)
        obj["max"] = JSON::Any.new(max_v.map { |v| JSON::Any.new(v.to_f64) }.to_a)
      end
      idx = @accessors.size
      @accessors << JSON::Any.new(obj)
      idx
    end

    private def append_vec4_accessor(values : Array(Float32)) : Int32
      pad_bin!
      start = @bin.size
      values.each { |v| @bin.write_bytes(v, LE) }
      view = append_view(start, values.size * 4)
      idx = @accessors.size
      @accessors << JSON::Any.new({
        "bufferView"    => JSON::Any.new(view.to_i64),
        "componentType" => JSON::Any.new(5126_i64),
        "count"         => JSON::Any.new((values.size // 4).to_i64),
        "type"          => JSON::Any.new("VEC4"),
      })
      idx
    end

    private def gltf_wrap(wrap : G::Wrap3D) : Int32
      case wrap
      in .clamp?  then 33071 # CLAMP_TO_EDGE
      in .repeat? then 10497 # REPEAT
      in .mirror? then 33648 # MIRRORED_REPEAT
      end
    end

    private def sampler_index_for(sampler : G::Sampler3D) : Int32
      mag = sampler.mag.nearest? ? 9728 : 9729
      min = case {sampler.min, sampler.mip}
            when {G::Filter::Nearest, G::MipFilter::None}    then 9728
            when {G::Filter::Linear, G::MipFilter::None}     then 9729
            when {G::Filter::Nearest, G::MipFilter::Nearest} then 9984
            when {G::Filter::Linear, G::MipFilter::Nearest}  then 9985
            when {G::Filter::Nearest, G::MipFilter::Linear}  then 9986
            else                                                  9987
            end
      ws = gltf_wrap(sampler.wrap_u)
      wt = gltf_wrap(sampler.wrap_v)
      key = {mag, min, ws, wt}
      @sampler_indices[key] ||= begin
        idx = @samplers.size
        @samplers << JSON::Any.new({
          "magFilter" => JSON::Any.new(mag.to_i64),
          "minFilter" => JSON::Any.new(min.to_i64),
          "wrapS"     => JSON::Any.new(ws.to_i64),
          "wrapT"     => JSON::Any.new(wt.to_i64),
        })
        idx
      end
    end

    private def texture_index_for(texture : G::Texture?, sampler : G::Sampler3D = G::Sampler3D.new) : Int32?
      tex = texture || return nil
      uris = @texture_uris || return nil
      uri = uris[tex]? || return nil
      samp_idx = sampler_index_for(sampler)
      @texture_indices[{uri, samp_idx}] ||= begin
        img_idx = @image_indices[uri] ||= begin
          i = @images.size
          @images << JSON::Any.new({"uri" => JSON::Any.new(uri)})
          i
        end
        t = @textures.size
        @textures << JSON::Any.new({
          "source"  => JSON::Any.new(img_idx.to_i64),
          "sampler" => JSON::Any.new(samp_idx.to_i64),
        })
        t
      end
    end

    private def append_material(mat : G::Material3D) : Int32
      pbr = build_pbr_block(mat)
      obj = {
        "pbrMetallicRoughness" => JSON::Any.new(pbr),
        "doubleSided"          => JSON::Any.new(mat.double_sided?),
      }
      if phys = mat.physical
        append_physical_maps(obj, phys)
      end
      append_alpha_mode(obj, mat)
      idx = @materials.size
      @materials << JSON::Any.new(obj)
      idx
    end

    private def build_pbr_block(mat : G::Material3D) : Hash(String, JSON::Any)
      pbr = {
        "baseColorFactor" => JSON::Any.new([
          JSON::Any.new(mat.tint.red.to_f64),
          JSON::Any.new(mat.tint.green.to_f64),
          JSON::Any.new(mat.tint.blue.to_f64),
          JSON::Any.new(mat.tint.alpha.to_f64),
        ]),
        "metallicFactor"  => JSON::Any.new((mat.physical.try(&.metallic) || 0_f32).to_f64),
        "roughnessFactor" => JSON::Any.new((mat.physical.try(&.roughness) || 0.72_f32).to_f64),
      }
      if tex_idx = texture_index_for(mat.texture, mat.sampler)
        pbr["baseColorTexture"] = texture_ref_json(tex_idx, mat.uv_set)
      end
      if (phys = mat.physical) && (mr = phys.metallic_roughness_map)
        if mr_idx = texture_index_for(mr.texture, mr.sampler)
          pbr["metallicRoughnessTexture"] = texture_ref_json(mr_idx, mr.uv_set)
        end
      end
      pbr
    end

    private def append_physical_maps(obj : Hash(String, JSON::Any), phys : G::PhysicalMaterial3D) : Nil
      append_emission(obj, phys.emission)
      if (norm = phys.normal_map) && (norm_idx = texture_index_for(norm.texture, norm.sampler))
        norm_obj = {"index" => JSON::Any.new(norm_idx.to_i64), "scale" => JSON::Any.new(phys.normal_scale.to_f64)}
        norm_obj["texCoord"] = JSON::Any.new(norm.uv_set.to_i64) if norm.uv_set > 0
        obj["normalTexture"] = JSON::Any.new(norm_obj)
      end
      if (occ = phys.occlusion_map) && (occ_idx = texture_index_for(occ.texture, occ.sampler))
        occ_obj = {"index" => JSON::Any.new(occ_idx.to_i64), "strength" => JSON::Any.new(phys.occlusion_strength.to_f64)}
        occ_obj["texCoord"] = JSON::Any.new(occ.uv_set.to_i64) if occ.uv_set > 0
        obj["occlusionTexture"] = JSON::Any.new(occ_obj)
      end
      if (emiss = phys.emissive_map) && (emiss_idx = texture_index_for(emiss.texture, emiss.sampler))
        obj["emissiveTexture"] = texture_ref_json(emiss_idx, emiss.uv_set)
      end
    end

    private def append_emission(obj : Hash(String, JSON::Any), emission : Garnet::Color) : Nil
      er, eg, eb = emission.red, emission.green, emission.blue
      max_e = {er, eg, eb}.max
      return unless max_e > 0_f32
      scale_e = max_e > 1_f32 ? 1_f32 / max_e : 1_f32
      obj["emissiveFactor"] = JSON::Any.new([
        JSON::Any.new((er * scale_e).clamp(0_f32, 1_f32).to_f64),
        JSON::Any.new((eg * scale_e).clamp(0_f32, 1_f32).to_f64),
        JSON::Any.new((eb * scale_e).clamp(0_f32, 1_f32).to_f64),
      ])
      if max_e > 1_f32
        obj["extensions"] = JSON::Any.new({
          "KHR_materials_emissive_strength" => JSON::Any.new({
            "emissiveStrength" => JSON::Any.new(max_e.to_f64),
          }),
        })
      end
    end

    private def append_alpha_mode(obj : Hash(String, JSON::Any), mat : G::Material3D) : Nil
      case mat.alpha
      when .cutout?
        obj["alphaMode"] = JSON::Any.new("MASK")
        obj["alphaCutoff"] = JSON::Any.new(mat.cutoff.to_f64)
      when .blend?, .additive?
        obj["alphaMode"] = JSON::Any.new("BLEND")
      else
      end
    end

    private def texture_ref_json(index : Int32, uv_set : Int32) : JSON::Any
      ref = {"index" => JSON::Any.new(index.to_i64)}
      ref["texCoord"] = JSON::Any.new(uv_set.to_i64) if uv_set > 0
      JSON::Any.new(ref)
    end
  end
end
