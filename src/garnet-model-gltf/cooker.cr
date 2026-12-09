require "json"
require "base64"

module Garnet::GLTF
  # Build-time cooking options for non-destructive GLB optimization.
  #
  # Cooking leaves the source `.glb` untouched on disk and writes an optimized
  # `.glb` artifact containing pre-computed QEM LOD chains (in `extras.garnet_lods`),
  # optional LOD0 triangle capping (`max_triangles`), and optional downscaled
  # embedded PBR textures (`max_texture_size`, with tangent-space normal
  # renormalization).
  record CookOptions,
    generate_lods : Bool = true,
    lod_ratios : Array(Float32) = [1.0_f32, 0.5_f32, 0.22_f32, 0.08_f32],
    lod_screen_fractions : Array(Float32) = [0.35_f32, 0.14_f32, 0.05_f32, 0.0_f32],
    lod_min_triangles : Int32 = 256,
    max_triangles : Int32 = 0,
    max_texture_size : Int32 = 0,
    preserve_uv_seams : Bool = true,
    lock_boundaries : Bool = false do
    def active? : Bool
      @generate_lods || @max_triangles > 0 || @max_texture_size > 0
    end

    def to_lod_settings : A::LODSettings
      A::LODSettings.new(
        ratios: @lod_ratios,
        screen_fractions: @lod_screen_fractions,
        min_triangles: @lod_min_triangles,
        preserve_seams: @preserve_uv_seams,
        lock_boundaries: @lock_boundaries,
      )
    end
  end

  # Non-destructive GLB-to-GLB build-time cooker that preserves the full glTF 2.0
  # scene graph, skins, animations, materials, PBR maps, and extensions while
  # embedding pre-computed QEM LOD tiers and downscaling oversized embedded
  # textures into the artifact's BIN chunk.
  class Cooker
    private LE         = IO::ByteFormat::LittleEndian
    private JSON_CHUNK = 0x4e4f534a_u32
    private BIN_CHUNK  = 0x004e4942_u32

    def self.cook(encoded : Bytes, options : CookOptions = CookOptions.new, *,
                  decoder : G::ImageDecoder? = G::ImageDecoder.default?) : Bytes
      return encoded unless options.active?
      return encoded unless encoded.size >= 20 && encoded[0, 4] == "glTF".to_slice
      new(encoded, options, decoder).cook
    end

    @doc : Hash(String, JSON::Any)
    @orig_bin : Bytes
    @new_bin = IO::Memory.new
    @buffer_views : Array(JSON::Any)
    @accessors : Array(JSON::Any)
    @changed = false

    def initialize(encoded : Bytes, @options : CookOptions, @decoder : G::ImageDecoder?)
      json_bytes, bin = split_glb(encoded)
      parsed = JSON.parse(String.new(json_bytes))
      @doc = parsed.as_h? || raise Error.new("GLB JSON root must be an object")
      @orig_bin = bin || Bytes.empty
      @buffer_views = @doc["bufferViews"]?.try(&.as_a?) || [] of JSON::Any
      @accessors = @doc["accessors"]?.try(&.as_a?) || [] of JSON::Any
      @encoded = encoded
    end

    def cook : Bytes
      buffers = @doc["buffers"]?.try(&.as_a?)
      return @encoded if buffers.nil? || buffers.empty?
      return @encoded if buffers[0].as_h?.try(&.has_key?("uri"))

      # Step 1: Plan embedded texture downscaling (if requested)
      replaced_views = {} of Int32 => Bytes
      appended_images = [] of Tuple(Hash(String, JSON::Any), Bytes)
      if @options.max_texture_size > 0 && (dec = @decoder)
        plan_texture_downscaling(dec, replaced_views, appended_images)
      end

      # Step 2: Plan mesh LOD0 capping & QEM LOD chain generation
      planned_meshes = plan_mesh_lods

      return @encoded unless @changed

      # Step 3: Compact/rebuild buffer 0 BIN chunk (replacing downscaled images zero-waste)
      rebuild_base_bin(replaced_views)

      # Step 4: Append any newly embedded images (e.g. from data: URIs or shared views)
      appended_images.each do |(img_hash, png_bytes)|
        bv_idx = append_raw_view(png_bytes)
        img_hash["bufferView"] = JSON::Any.new(bv_idx.to_i64)
        img_hash["mimeType"] = JSON::Any.new("image/png")
        img_hash.delete("uri")
      end

      # Step 5: Append generated LOD0/LOD1..N geometry buffers and patch primitive JSON
      apply_planned_meshes(planned_meshes)

      pad_bin!
      bin_bytes = @new_bin.to_slice
      buffers[0].as_h["byteLength"] = JSON::Any.new(bin_bytes.size.to_i64)
      @doc["bufferViews"] = JSON::Any.new(@buffer_views)
      @doc["accessors"] = JSON::Any.new(@accessors)

      encode_glb(bin_bytes)
    end

    private record PlannedPrimitive,
      primitive : Hash(String, JSON::Any),
      lod0_override : G::Mesh3D?,
      lod0_screen_fraction : Float32,
      extra_lods : Array(Tuple(G::SimplifiedMesh, Float32))

    private def plan_texture_downscaling(decoder : G::ImageDecoder,
                                         replaced_views : Hash(Int32, Bytes),
                                         appended_images : Array(Tuple(Hash(String, JSON::Any), Bytes))) : Nil
      images = @doc["images"]?.try(&.as_a?) || return
      return if images.empty?

      roles = classify_image_roles
      accessor_views = collect_accessor_views
      image_view_refs = count_image_view_refs(images)
      limit = @options.max_texture_size

      images.each_with_index do |img_any, img_idx|
        img_hash = img_any.as_h? || next
        bytes, bv_idx = extract_embedded_image_bytes(img_hash)
        next unless bytes
        space, is_normal = roles[img_idx]? || {G::ColorSpace::SRGB, false}
        png_bytes = downscale_image_bytes(decoder, bytes, limit, space, is_normal) || next
        @changed = true
        if bv_idx && !accessor_views.includes?(bv_idx) && image_view_refs[bv_idx] == 1
          replaced_views[bv_idx] = png_bytes
          img_hash["mimeType"] = JSON::Any.new("image/png")
        else
          appended_images << {img_hash, png_bytes}
        end
      end
    end

    private def collect_accessor_views : Set(Int32)
      views = Set(Int32).new
      @accessors.each do |acc|
        if bv = acc.as_h?.try(&.["bufferView"]?).try(&.as_i?)
          views << bv
        end
      end
      views
    end

    private def count_image_view_refs(images : Array(JSON::Any)) : Hash(Int32, Int32)
      refs = Hash(Int32, Int32).new(0)
      images.each do |img|
        if bv = img.as_h?.try(&.["bufferView"]?).try(&.as_i?)
          refs[bv] += 1
        end
      end
      refs
    end

    private def extract_embedded_image_bytes(img_hash : Hash(String, JSON::Any)) : Tuple(Bytes?, Int32?)
      if bv_idx = img_hash["bufferView"]?.try(&.as_i?)
        return {read_bin_view(bv_idx), bv_idx}
      end
      if uri = img_hash["uri"]?.try(&.as_s?)
        return {decode_data_uri(uri), nil}
      end
      {nil, nil}
    end

    private def read_bin_view(bv_idx : Int32) : Bytes?
      bv = @buffer_views[bv_idx]?.try(&.as_h?) || return nil
      return nil unless (bv["buffer"]?.try(&.as_i?) || 0) == 0
      off = bv["byteOffset"]?.try(&.as_i?) || 0
      len = bv["byteLength"]?.try(&.as_i?) || return nil
      return nil if off < 0 || len <= 0 || off + len > @orig_bin.size
      @orig_bin[off, len]
    end

    private def decode_data_uri(uri : String) : Bytes?
      return nil unless uri.starts_with?("data:")
      meta, data = uri.split(',', limit: 2)
      meta.ends_with?(";base64") ? Base64.decode(data) : nil
    end

    private def downscale_image_bytes(decoder : G::ImageDecoder, bytes : Bytes, limit : Int32,
                                      space : G::ColorSpace, is_normal : Bool) : Bytes?
      info = decoder.info(IO::Memory.new(bytes, writeable: false))
      return nil if info.width <= limit && info.height <= limit
      decoded = decoder.decode(IO::Memory.new(bytes, writeable: false))
      typed = G::Image.new(decoded.width, decoded.height, decoded.pixels, decoded.row_stride, space, decoded.alpha_mode)
      G::PNG.encode(typed.downscale(limit, normal_map: is_normal))
    rescue Exception
      nil
    end

    # Maps image index => {ColorSpace, normal_map?}.
    private def classify_image_roles : Hash(Int32, Tuple(G::ColorSpace, Bool))
      roles = {} of Int32 => Tuple(G::ColorSpace, Bool)
      textures = @doc["textures"]?.try(&.as_a?) || return roles
      materials = @doc["materials"]?.try(&.as_a?) || return roles

      materials.each do |mat_any|
        mat = mat_any.as_h? || next
        classify_material_images(mat, textures, roles)
      end
      roles
    end

    private def classify_material_images(mat : Hash(String, JSON::Any), textures : Array(JSON::Any),
                                         roles : Hash(Int32, Tuple(G::ColorSpace, Bool))) : Nil
      if pbr = mat["pbrMetallicRoughness"]?.try(&.as_h?)
        tag_image_role(pbr["baseColorTexture"]?, textures, roles, G::ColorSpace::SRGB, false, overwrite: true)
        tag_image_role(pbr["metallicRoughnessTexture"]?, textures, roles, G::ColorSpace::Linear, false, overwrite: false)
      end
      tag_image_role(mat["emissiveTexture"]?, textures, roles, G::ColorSpace::SRGB, false, overwrite: false)
      tag_image_role(mat["occlusionTexture"]?, textures, roles, G::ColorSpace::Linear, false, overwrite: false)
      tag_image_role(mat["normalTexture"]?, textures, roles, G::ColorSpace::Linear, true, overwrite: true)
    end

    private def tag_image_role(tex_ref : JSON::Any?, textures : Array(JSON::Any),
                               roles : Hash(Int32, Tuple(G::ColorSpace, Bool)),
                               space : G::ColorSpace, is_normal : Bool, *, overwrite : Bool) : Nil
      tid = tex_ref.try(&.as_h?).try(&.["index"]?).try(&.as_i?) || return
      img_idx = textures[tid]?.try(&.as_h?).try(&.["source"]?).try(&.as_i?) || return
      if overwrite
        roles[img_idx] = {space, is_normal}
      else
        roles[img_idx] ||= {space, is_normal}
      end
    end

    private def plan_mesh_lods : Array(PlannedPrimitive)
      planned = [] of PlannedPrimitive
      meshes = @doc["meshes"]?.try(&.as_a?) || return planned
      lod_settings = @options.to_lod_settings

      meshes.each do |mesh_any|
        prims = mesh_any.as_h?.try(&.["primitives"]?).try(&.as_a?) || next
        prims.each do |prim_any|
          if plan = plan_single_primitive(prim_any, lod_settings)
            planned << plan
          end
        end
      end
      planned
    end

    private def plan_single_primitive(prim_any : JSON::Any, lod_settings : A::LODSettings) : PlannedPrimitive?
      prim = prim_any.as_h? || return nil
      return nil unless (prim["mode"]?.try(&.as_i?) || 4) == 4
      attrs = prim["attributes"]?.try(&.as_h?) || return nil
      return nil if attrs.has_key?("JOINTS_0") || attrs.has_key?("WEIGHTS_0") || prim.has_key?("targets")

      mesh3d = read_primitive_mesh(attrs, prim["indices"]?) || return nil
      lod0_override, working_mesh = maybe_cap_lod0(mesh3d)
      extra_lods = maybe_build_extra_lods(prim, working_mesh, lod_settings)
      return nil if lod0_override.nil? && extra_lods.empty?

      @changed = true
      lod0_frac = lod_settings.screen_fraction_for(0, extra_lods.size + 1)
      PlannedPrimitive.new(prim, lod0_override, lod0_frac, extra_lods)
    end

    private def maybe_cap_lod0(mesh3d : G::Mesh3D) : Tuple(G::Mesh3D?, G::Mesh3D)
      tris = mesh3d.indices.size // 3
      return {nil, mesh3d} unless @options.max_triangles > 0 && tris > @options.max_triangles
      capped = G::MeshSimplifier.simplify(
        mesh3d, @options.max_triangles,
        preserve_seams: @options.preserve_uv_seams,
        lock_boundaries: @options.lock_boundaries,
      )
      {capped.mesh, capped.mesh}
    end

    private def maybe_build_extra_lods(prim : Hash(String, JSON::Any), working_mesh : G::Mesh3D,
                                       lod_settings : A::LODSettings) : Array(Tuple(G::SimplifiedMesh, Float32))
      extra_lods = [] of Tuple(G::SimplifiedMesh, Float32)
      already_has = prim["extras"]?.try(&.as_h?).try(&.has_key?("garnet_lods")) || false
      tris = working_mesh.indices.size // 3
      return extra_lods if already_has || !@options.generate_lods || tris < @options.lod_min_triangles || @options.lod_ratios.size <= 1

      chain = G::MeshSimplifier.build_lod_chain(
        working_mesh, @options.lod_ratios,
        preserve_seams: @options.preserve_uv_seams,
        lock_boundaries: @options.lock_boundaries,
      )
      (1...chain.size).each do |idx|
        extra_lods << {chain[idx], lod_settings.screen_fraction_for(idx, chain.size)}
      end
      extra_lods
    end

    private def apply_planned_meshes(planned : Array(PlannedPrimitive)) : Nil
      planned.each do |plan|
        prim = plan.primitive
        if override = plan.lod0_override
          attrs_map, idx_acc = append_mesh_accessors(override)
          prim["attributes"] = JSON::Any.new(attrs_map)
          prim["indices"] = JSON::Any.new(idx_acc.to_i64)
        end
        unless plan.extra_lods.empty?
          lod_entries = plan.extra_lods.map do |(simplified, min_frac)|
            attrs_map, idx_acc = append_mesh_accessors(simplified.mesh)
            JSON::Any.new({
              "attributes"          => JSON::Any.new(attrs_map),
              "indices"             => JSON::Any.new(idx_acc.to_i64),
              "min_screen_fraction" => JSON::Any.new(min_frac.to_f64),
              "error"               => JSON::Any.new(simplified.error.to_f64),
              "ratio"               => JSON::Any.new(simplified.ratio.to_f64),
            })
          end
          extras = prim["extras"]?.try(&.as_h?) || {} of String => JSON::Any
          extras["garnet_lod0_screen_fraction"] = JSON::Any.new(plan.lod0_screen_fraction.to_f64)
          extras["garnet_lods"] = JSON::Any.new(lod_entries)
          prim["extras"] = JSON::Any.new(extras)
        end
      end
    end

    private def append_mesh_accessors(mesh : G::Mesh3D) : Tuple(Hash(String, JSON::Any), Int32)
      pos_acc = append_vec3_accessor(mesh.positions.to_a, compute_bounds: true)
      idx_acc = append_u32_accessor(mesh.indices.to_a)
      attrs = {"POSITION" => JSON::Any.new(pos_acc.to_i64)}
      if normals = mesh.normals
        attrs["NORMAL"] = JSON::Any.new(append_vec3_accessor(normals.to_a).to_i64)
      end
      if uvs = mesh.uvs
        attrs["TEXCOORD_0"] = JSON::Any.new(append_vec2_accessor(uvs.to_a).to_i64)
      end
      mesh.extra_uvs.each_with_index(1) do |set, idx|
        attrs["TEXCOORD_#{idx}"] = JSON::Any.new(append_vec2_accessor(set.to_a).to_i64)
      end
      if colors = mesh.colors
        attrs["COLOR_0"] = JSON::Any.new(append_vec4_accessor(colors.to_a).to_i64)
      end
      if tangents = mesh.tangents
        attrs["TANGENT"] = JSON::Any.new(append_vec4_accessor(tangents.to_a).to_i64)
      end
      {attrs, idx_acc}
    end

    private def rebuild_base_bin(replaced_views : Hash(Int32, Bytes)) : Nil
      @buffer_views.each_with_index do |bv_any, idx|
        bv = bv_any.as_h? || next
        next unless (bv["buffer"]?.try(&.as_i?) || 0) == 0
        pad_bin!
        new_off = @new_bin.size
        if replacement = replaced_views[idx]?
          @new_bin.write(replacement)
          bv["byteOffset"] = JSON::Any.new(new_off.to_i64)
          bv["byteLength"] = JSON::Any.new(replacement.size.to_i64)
        else
          old_off = bv["byteOffset"]?.try(&.as_i?) || 0
          old_len = bv["byteLength"]?.try(&.as_i?) || 0
          if old_len > 0 && old_off >= 0 && old_off + old_len <= @orig_bin.size
            @new_bin.write(@orig_bin[old_off, old_len])
          end
          bv["byteOffset"] = JSON::Any.new(new_off.to_i64)
        end
      end
    end

    private def pad_bin! : Nil
      while @new_bin.size % 4 != 0
        @new_bin.write_byte(0_u8)
      end
    end

    private def append_raw_view(bytes : Bytes) : Int32
      pad_bin!
      start = @new_bin.size
      @new_bin.write(bytes)
      idx = @buffer_views.size
      @buffer_views << JSON::Any.new({
        "buffer"     => JSON::Any.new(0_i64),
        "byteOffset" => JSON::Any.new(start.to_i64),
        "byteLength" => JSON::Any.new(bytes.size.to_i64),
      })
      idx
    end

    private def append_u32_accessor(values : Array(UInt32)) : Int32
      pad_bin!
      start = @new_bin.size
      values.each { |v| @new_bin.write_bytes(v, LE) }
      bv = append_view_entry(start, values.size * 4)
      idx = @accessors.size
      @accessors << JSON::Any.new({
        "bufferView"    => JSON::Any.new(bv.to_i64),
        "componentType" => JSON::Any.new(5125_i64),
        "count"         => JSON::Any.new(values.size.to_i64),
        "type"          => JSON::Any.new("SCALAR"),
      })
      idx
    end

    private def append_vec2_accessor(values : Array(Float32)) : Int32
      pad_bin!
      start = @new_bin.size
      values.each { |v| @new_bin.write_bytes(v, LE) }
      bv = append_view_entry(start, values.size * 4)
      idx = @accessors.size
      @accessors << JSON::Any.new({
        "bufferView"    => JSON::Any.new(bv.to_i64),
        "componentType" => JSON::Any.new(5126_i64),
        "count"         => JSON::Any.new((values.size // 2).to_i64),
        "type"          => JSON::Any.new("VEC2"),
      })
      idx
    end

    private def append_vec3_accessor(values : Array(Float32), *, compute_bounds : Bool = false) : Int32
      pad_bin!
      start = @new_bin.size
      min_v = StaticArray[Float32::INFINITY, Float32::INFINITY, Float32::INFINITY]
      max_v = StaticArray[-Float32::INFINITY, -Float32::INFINITY, -Float32::INFINITY]
      values.each_with_index do |v, i|
        @new_bin.write_bytes(v, LE)
        if compute_bounds
          c = i % 3
          min_v[c] = v if v < min_v[c]
          max_v[c] = v if v > max_v[c]
        end
      end
      bv = append_view_entry(start, values.size * 4)
      obj = {
        "bufferView"    => JSON::Any.new(bv.to_i64),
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
      start = @new_bin.size
      values.each { |v| @new_bin.write_bytes(v, LE) }
      bv = append_view_entry(start, values.size * 4)
      idx = @accessors.size
      @accessors << JSON::Any.new({
        "bufferView"    => JSON::Any.new(bv.to_i64),
        "componentType" => JSON::Any.new(5126_i64),
        "count"         => JSON::Any.new((values.size // 4).to_i64),
        "type"          => JSON::Any.new("VEC4"),
      })
      idx
    end

    private def append_view_entry(start : Int32, length : Int32) : Int32
      idx = @buffer_views.size
      @buffer_views << JSON::Any.new({
        "buffer"     => JSON::Any.new(0_i64),
        "byteOffset" => JSON::Any.new(start.to_i64),
        "byteLength" => JSON::Any.new(length.to_i64),
      })
      idx
    end

    private def read_primitive_mesh(attrs : Hash(String, JSON::Any), indices_ref : JSON::Any?) : G::Mesh3D?
      pos_ref = attrs["POSITION"]? || return nil
      positions = read_floats(pos_ref, 3) || return nil
      normals = attrs["NORMAL"]?.try { |ref| read_floats(ref, 3) }
      uv = attrs["TEXCOORD_0"]?.try { |ref| read_floats(ref, 2) }
      extra_uvs = [] of G::Stream(Float32)
      (1...G::Mesh3D::MAX_UV_SETS).each do |set_idx|
        if ref = attrs["TEXCOORD_#{set_idx}"]?
          if vals = read_floats(ref, 2)
            extra_uvs << G::Stream(Float32).new(vals)
          end
        else
          break
        end
      end
      colors = attrs["COLOR_0"]?.try { |ref| read_colors(ref) }
      tangents = attrs["TANGENT"]?.try { |ref| read_floats(ref, 4) }
      indices = if ref = indices_ref
                  read_uints(ref) || return nil
                else
                  Array(UInt32).new(positions.size // 3, &.to_u32)
                end
      return nil if indices.size < 3 || indices.size % 3 != 0

      G::Mesh3D.new(
        G::Stream(Float32).new(positions),
        G::Stream(UInt32).new(indices),
        uvs: uv.try { |v| G::Stream(Float32).new(v) },
        normals: normals.try { |v| G::Stream(Float32).new(v) },
        colors: colors.try { |v| G::Stream(Float32).new(v) },
        extra_uvs: extra_uvs,
        tangents: tangents.try { |v| G::Stream(Float32).new(v) },
      )
    rescue Exception
      nil
    end

    private record AccessorSlice, base : Int32, stride : Int32, count : Int32, comp : Int32, comp_size : Int32

    private def resolve_accessor(ref : JSON::Any, arity : Int32, allowed_comps : Tuple) : AccessorSlice?
      acc, bv = resolve_accessor_view(ref) || return nil
      comp = acc["componentType"].as_i
      return nil unless allowed_comps.includes?(comp)
      comp_size = component_byte_size(comp) || return nil
      elem_size = arity * comp_size
      count = acc["count"].as_i
      base = (bv["byteOffset"]?.try(&.as_i?) || 0) + (acc["byteOffset"]?.try(&.as_i?) || 0)
      stride = bv["byteStride"]?.try(&.as_i?) || elem_size
      return nil if base < 0 || base + (count - 1) * stride + elem_size > @orig_bin.size
      AccessorSlice.new(base, stride, count, comp, comp_size)
    end

    private def resolve_accessor_view(ref : JSON::Any) : Tuple(Hash(String, JSON::Any), Hash(String, JSON::Any))?
      acc = @accessors[ref.as_i]?.try(&.as_h?) || return nil
      return nil if acc.has_key?("sparse")
      bv_idx = acc["bufferView"]?.try(&.as_i?) || return nil
      bv = @buffer_views[bv_idx]?.try(&.as_h?) || return nil
      return nil unless (bv["buffer"]?.try(&.as_i?) || 0) == 0
      {acc, bv}
    end

    private def component_byte_size(comp : Int32) : Int32?
      case comp
      when 5120, 5121 then 1
      when 5122, 5123 then 2
      when 5125, 5126 then 4
      else                 nil
      end
    end

    private def decode_float_component(slice : Bytes, comp : Int32) : Float32
      case comp
      when 5120 then {slice[0].unsafe_as(Int8).to_f32 / 127_f32, -1_f32}.max
      when 5121 then slice[0].to_f32 / 255_f32
      when 5122 then {LE.decode(Int16, slice).to_f32 / 32767_f32, -1_f32}.max
      when 5123 then LE.decode(UInt16, slice).to_f32 / 65535_f32
      else           LE.decode(Float32, slice)
      end
    end

    private def read_floats(ref : JSON::Any, arity : Int32) : Array(Float32)?
      slice = resolve_accessor(ref, arity, {5120, 5121, 5122, 5123, 5126}) || return nil
      result = Array(Float32).new(slice.count * arity)
      slice.count.times do |i|
        at = slice.base + i * slice.stride
        arity.times do |comp_idx|
          result << decode_float_component(@orig_bin[at + comp_idx * slice.comp_size, slice.comp_size], slice.comp)
        end
      end
      result
    end

    private def read_colors(ref : JSON::Any) : Array(Float32)?
      acc = @accessors[ref.as_i]?.try(&.as_h?) || return nil
      case acc["type"].as_s
      when "VEC4" then read_floats(ref, 4)
      when "VEC3"
        vals = read_floats(ref, 3) || return nil
        Array(Float32).new(vals.size // 3 * 4) { |i| i % 4 == 3 ? 1_f32 : vals[i // 4 * 3 + i % 4] }
      else
        nil
      end
    end

    private def read_uints(ref : JSON::Any) : Array(UInt32)?
      slice = resolve_accessor(ref, 1, {5121, 5123, 5125}) || return nil
      Array(UInt32).new(slice.count) do |i|
        bytes = @orig_bin[slice.base + i * slice.stride, slice.comp_size]
        case slice.comp
        when 5121 then bytes[0].to_u32
        when 5123 then LE.decode(UInt16, bytes).to_u32
        else           LE.decode(UInt32, bytes)
        end
      end
    end

    private def split_glb(bytes : Bytes) : Tuple(Bytes, Bytes?)
      unless bytes.size >= 20 && LE.decode(UInt32, bytes[4, 4]) == 2 && LE.decode(UInt32, bytes[8, 4]) == bytes.size
        raise Error.new("Invalid GLB 2.0 header")
      end
      offset = 12_i64
      json = bin = nil
      while offset < bytes.size
        raise Error.new("Truncated GLB chunk header") if offset + 8 > bytes.size
        length = LE.decode(UInt32, bytes[offset, 4]).to_i64
        kind = LE.decode(UInt32, bytes[offset + 4, 4])
        raise Error.new("Invalid GLB chunk extent") if length % 4 != 0 || offset + 8 + length > bytes.size
        data = bytes[offset + 8, length]
        case kind
        when JSON_CHUNK then json = data
        when BIN_CHUNK  then bin = data
        end
        offset += 8 + length
      end
      {json || raise(Error.new("Missing GLB JSON chunk")), bin}
    end

    private def encode_glb(bin_bytes : Bytes) : Bytes
      json_io = IO::Memory.new
      json_io << JSON::Any.new(@doc).to_json
      while json_io.size % 4 != 0
        json_io.write_byte(0x20_u8)
      end
      json_bytes = json_io.to_slice

      total_length = 12 + 8 + json_bytes.size + 8 + bin_bytes.size
      out = IO::Memory.new(total_length)
      out.write("glTF".to_slice)
      out.write_bytes(2_u32, LE)
      out.write_bytes(total_length.to_u32, LE)
      out.write_bytes(json_bytes.size.to_u32, LE)
      out.write_bytes(JSON_CHUNK, LE)
      out.write(json_bytes)
      out.write_bytes(bin_bytes.size.to_u32, LE)
      out.write_bytes(BIN_CHUNK, LE)
      out.write(bin_bytes)
      out.to_slice
    end
  end
end
