require "spec"
require "compress/zlib"
require "../src/garnet-model-gltf"

private alias G = Garnet::Graphics
private alias M = Garnet::Math

# Minimal pure-Crystal PNG decoder for RGBA8 filter-0 PNGs emitted by `Graphics::PNG.encode`.
private class SimplePNGDecoder < G::ImageDecoder
  private BE = IO::ByteFormat::BigEndian

  def info(io : IO) : G::ImageInfo
    bytes = io.getb_to_end
    w, h = parse_ihdr(bytes)
    G::ImageInfo.new(w, h)
  end

  def decode(io : IO) : G::Image
    bytes = io.getb_to_end
    w, h = parse_ihdr(bytes)
    idat = IO::Memory.new
    pos = 8
    while pos + 12 <= bytes.size
      len = BE.decode(UInt32, bytes[pos, 4]).to_i
      kind = String.new(bytes[pos + 4, 4])
      data = bytes[pos + 8, len]
      idat.write(data) if kind == "IDAT"
      pos += 12 + len
      break if kind == "IEND"
    end
    raw = Compress::Zlib::Reader.open(IO::Memory.new(idat.to_slice, writeable: false), &.getb_to_end)
    pixels = Bytes.new(w * h * 4)
    row_bytes = w * 4
    h.times do |y|
      pixels[y * row_bytes, row_bytes].copy_from(raw[y * (row_bytes + 1) + 1, row_bytes])
    end
    G::Image.new(w, h, pixels)
  end

  private def parse_ihdr(bytes : Bytes) : Tuple(Int32, Int32)
    raise IO::Error.new("Not PNG") unless bytes.size >= 33 && bytes[0, 8] == Bytes[137, 80, 78, 71, 13, 10, 26, 10]
    w = BE.decode(UInt32, bytes[16, 4]).to_i
    h = BE.decode(UInt32, bytes[20, 4]).to_i
    {w, h}
  end
end

# Builds a self-contained GLB with a high-poly UV-seamed mesh (512 tris) and
# 4 embedded 16x16 PBR PNG textures (baseColor, normal, metallicRoughness, occlusion).
private def build_pbr_highpoly_glb : Bytes
  cells = 16
  stride = cells + 1
  positions = [] of Float32
  normals = [] of Float32
  uvs = [] of Float32
  tangents = [] of Float32
  indices = [] of UInt32
  stride.times do |row|
    stride.times do |col|
      positions << col.to_f32 << ::Math.sin(col * 0.4).to_f32 * 0.3_f32 << row.to_f32
      normals << 0_f32 << 1_f32 << 0_f32
      uvs << (col.to_f32 / cells) << (row.to_f32 / cells)
      tangents << 1_f32 << 0_f32 << 0_f32 << 1_f32
    end
  end
  cells.times do |row|
    cells.times do |col|
      a = (row * stride + col).to_u32
      b = a + 1_u32
      c = a + stride.to_u32
      d = c + 1_u32
      indices << a << c << b << b << c << d
    end
  end

  # Embedded 16x16 PNGs
  albedo_png = G::PNG.encode(G::Image.new(16, 16, Bytes.new(16 * 16 * 4, 200_u8), color_space: G::ColorSpace::SRGB))
  norm_pixels = Bytes.new(16 * 16 * 4)
  (16 * 16).times do |i|
    nx = i.even? ? 0.6_f32 : -0.6_f32
    nz = 0.8_f32
    norm_pixels[i * 4] = ((nx * 0.5_f32 + 0.5_f32) * 255_f32).round.to_u8
    norm_pixels[i * 4 + 1] = 128_u8
    norm_pixels[i * 4 + 2] = ((nz * 0.5_f32 + 0.5_f32) * 255_f32).round.to_u8
    norm_pixels[i * 4 + 3] = 255_u8
  end
  normal_png = G::PNG.encode(G::Image.new(16, 16, norm_pixels, color_space: G::ColorSpace::Linear))
  mr_png = G::PNG.encode(G::Image.new(16, 16, Bytes.new(16 * 16 * 4, 150_u8), color_space: G::ColorSpace::Linear))
  occ_png = G::PNG.encode(G::Image.new(16, 16, Bytes.new(16 * 16 * 4, 240_u8), color_space: G::ColorSpace::Linear))

  le = IO::ByteFormat::LittleEndian
  bin = IO::Memory.new
  views = [] of JSON::Any
  pad = -> { while bin.size % 4 != 0
    bin.write_byte(0_u8)
  end }
  add_view = ->(start : Int32, len : Int32) {
    idx = views.size
    views << JSON::Any.new({"buffer" => JSON::Any.new(0_i64), "byteOffset" => JSON::Any.new(start.to_i64), "byteLength" => JSON::Any.new(len.to_i64)})
    idx
  }

  pad.call
  pos_start = bin.size
  positions.each { |v| bin.write_bytes(v, le) }
  pos_bv = add_view.call(pos_start, positions.size * 4)

  pad.call
  norm_start = bin.size
  normals.each { |v| bin.write_bytes(v, le) }
  norm_bv = add_view.call(norm_start, normals.size * 4)

  pad.call
  uv_start = bin.size
  uvs.each { |v| bin.write_bytes(v, le) }
  uv_bv = add_view.call(uv_start, uvs.size * 4)

  pad.call
  tan_start = bin.size
  tangents.each { |v| bin.write_bytes(v, le) }
  tan_bv = add_view.call(tan_start, tangents.size * 4)

  pad.call
  idx_start = bin.size
  indices.each { |v| bin.write_bytes(v, le) }
  idx_bv = add_view.call(idx_start, indices.size * 4)

  img_bvs = [albedo_png, normal_png, mr_png, occ_png].map do |png|
    pad.call
    s = bin.size
    bin.write(png)
    add_view.call(s, png.size)
  end
  pad.call
  bin_bytes = bin.to_slice

  vcount = positions.size // 3
  doc = {
    "asset"       => JSON::Any.new({"version" => JSON::Any.new("2.0")}),
    "buffers"     => JSON::Any.new([JSON::Any.new({"byteLength" => JSON::Any.new(bin_bytes.size.to_i64)})]),
    "bufferViews" => JSON::Any.new(views),
    "accessors"   => JSON::Any.new([
      JSON::Any.new({"bufferView" => JSON::Any.new(pos_bv.to_i64), "componentType" => JSON::Any.new(5126_i64), "count" => JSON::Any.new(vcount.to_i64), "type" => JSON::Any.new("VEC3")}),
      JSON::Any.new({"bufferView" => JSON::Any.new(norm_bv.to_i64), "componentType" => JSON::Any.new(5126_i64), "count" => JSON::Any.new(vcount.to_i64), "type" => JSON::Any.new("VEC3")}),
      JSON::Any.new({"bufferView" => JSON::Any.new(uv_bv.to_i64), "componentType" => JSON::Any.new(5126_i64), "count" => JSON::Any.new(vcount.to_i64), "type" => JSON::Any.new("VEC2")}),
      JSON::Any.new({"bufferView" => JSON::Any.new(tan_bv.to_i64), "componentType" => JSON::Any.new(5126_i64), "count" => JSON::Any.new(vcount.to_i64), "type" => JSON::Any.new("VEC4")}),
      JSON::Any.new({"bufferView" => JSON::Any.new(idx_bv.to_i64), "componentType" => JSON::Any.new(5125_i64), "count" => JSON::Any.new(indices.size.to_i64), "type" => JSON::Any.new("SCALAR")}),
    ]),
    "images"    => JSON::Any.new(img_bvs.map { |view_idx| JSON::Any.new({"bufferView" => JSON::Any.new(view_idx.to_i64), "mimeType" => JSON::Any.new("image/png")}) }),
    "textures"  => JSON::Any.new((0...4).map { |i| JSON::Any.new({"source" => JSON::Any.new(i.to_i64)}) }),
    "materials" => JSON::Any.new([
      JSON::Any.new({
        "name"                 => JSON::Any.new("PBRBrick"),
        "pbrMetallicRoughness" => JSON::Any.new({
          "baseColorTexture"         => JSON::Any.new({"index" => JSON::Any.new(0_i64)}),
          "metallicRoughnessTexture" => JSON::Any.new({"index" => JSON::Any.new(2_i64)}),
        }),
        "normalTexture"    => JSON::Any.new({"index" => JSON::Any.new(1_i64), "scale" => JSON::Any.new(1.0)}),
        "occlusionTexture" => JSON::Any.new({"index" => JSON::Any.new(3_i64), "strength" => JSON::Any.new(0.8)}),
      }),
    ]),
    "meshes" => JSON::Any.new([
      JSON::Any.new({
        "primitives" => JSON::Any.new([
          JSON::Any.new({
            "attributes" => JSON::Any.new({
              "POSITION"   => JSON::Any.new(0_i64),
              "NORMAL"     => JSON::Any.new(1_i64),
              "TEXCOORD_0" => JSON::Any.new(2_i64),
              "TANGENT"    => JSON::Any.new(3_i64),
            }),
            "indices"  => JSON::Any.new(4_i64),
            "material" => JSON::Any.new(0_i64),
          }),
        ]),
      }),
    ]),
    "nodes" => JSON::Any.new([JSON::Any.new({"name" => JSON::Any.new("hero"), "mesh" => JSON::Any.new(0_i64)})]),
  }

  json_str = JSON::Any.new(doc).to_json
  json_str = json_str.ljust((json_str.bytesize + 3) & ~3)
  total = 12 + 8 + json_str.bytesize + 8 + bin_bytes.size
  out = IO::Memory.new(total)
  out.write("glTF".to_slice)
  out.write_bytes(2_u32, le)
  out.write_bytes(total.to_u32, le)
  out.write_bytes(json_str.bytesize.to_u32, le)
  out.write_bytes(0x4e4f534a_u32, le)
  out.write(json_str.to_slice)
  out.write_bytes(bin_bytes.size.to_u32, le)
  out.write_bytes(0x004e4942_u32, le)
  out.write(bin_bytes)
  out.to_slice
end

describe "Garnet::GLTF build-time cooker, LOD loader, and PBR downsampling" do
  it "cooks pre-baked QEM LOD chains and downscaled PBR textures into GLB artifacts without mutating source" do
    raw = build_pbr_highpoly_glb
    raw_copy = raw.dup
    decoder = SimplePNGDecoder.new

    opts = Garnet::GLTF::CookOptions.new(
      generate_lods: true,
      lod_ratios: [1.0_f32, 0.5_f32, 0.2_f32],
      lod_min_triangles: 64,
      max_texture_size: 8,
    )
    cooked = Garnet::GLTF::Cooker.cook(raw, opts, decoder: decoder)
    raw.should eq(raw_copy) # source bytes untouched

    # Load cooked GLB with generate_lods: false -> pre-cooked LODs are read directly!
    asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(cooked), decoder: decoder, generate_lods: false)
    asset.has_lods?.should be_true
    asset.lod_count.should eq(3)

    prim = asset.nodes[0].primitives[0]
    prim.lods.size.should eq(3)
    (prim.lods[0].mesh.indices.size // 3).should eq(512)
    (prim.lods[1].mesh.indices.size // 3).should be < 512
    (prim.lods[2].mesh.indices.size // 3).should be < (prim.lods[1].mesh.indices.size // 3)

    # Full vertex attributes survive cooking on every LOD tier
    prim.lods.each do |lod|
      lod.mesh.normals.should_not be_nil
      lod.mesh.uvs.should_not be_nil
      lod.mesh.tangents.should_not be_nil
    end

    # All 4 PBR textures survive cooking, are downscaled to 8x8, and enable mipmaps
    mat = prim.material
    base_tex = mat.texture || fail "missing base texture"
    {base_tex.width, base_tex.height}.should eq({8, 8})
    base_tex.mipmaps?.should be_true
    mat.sampler.mipmapped?.should be_true

    phys = mat.physical || fail "missing physical material"
    norm_tex = (phys.normal_map || fail "missing normal map").texture
    {norm_tex.width, norm_tex.height}.should eq({8, 8})
    norm_tex.resource.info.color_space.linear?.should be_true
    norm_tex.mipmaps?.should be_true
    # Normal map was renormalized to +Z (B >= 250) during downscaling
    norm_dec = norm_tex.resource.decoder || fail "missing normal decoder"
    norm_img = norm_tex.resource.source.as(Garnet::Content::Source).open { |io| norm_dec.decode(io) }
    norm_img.bytes[2].should be >= 250_u8

    mr_tex = (phys.metallic_roughness_map || fail "missing metallicRoughness map").texture
    {mr_tex.width, mr_tex.height}.should eq({8, 8})
    mr_tex.resource.info.color_space.linear?.should be_true

    occ_tex = (phys.occlusion_map || fail "missing occlusion map").texture
    {occ_tex.width, occ_tex.height}.should eq({8, 8})
    occ_tex.resource.info.color_space.linear?.should be_true
  end

  it "supports per-platform LOD0 triangle cap and runtime on-demand downsampling" do
    raw = build_pbr_highpoly_glb
    decoder = SimplePNGDecoder.new

    # Mobile platform cook: cap LOD0 to 160 tris and textures to 4x4
    mobile_opts = Garnet::GLTF::CookOptions.new(
      generate_lods: true,
      lod_ratios: [1.0_f32, 0.5_f32],
      lod_min_triangles: 64,
      max_triangles: 160,
      max_texture_size: 4,
    )
    mobile_glb = Garnet::GLTF::Cooker.cook(raw, mobile_opts, decoder: decoder)
    mobile_asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(mobile_glb), decoder: decoder)
    (mobile_asset.nodes[0].primitives[0].mesh.indices.size // 3).should be <= 170
    (mobile_asset.nodes[0].primitives[0].material.texture || fail "missing mobile texture").width.should eq(4)
    mobile_asset.has_lods?.should be_true

    # Runtime on-demand downscaling & LOD generation on untouched source GLB
    runtime_asset = Garnet::GLTF.load(
      Garnet::Content::MemorySource.new(raw),
      decoder: decoder,
      max_texture_size: 8,
      generate_lods: true,
      lod_settings: Garnet::Model::LODSettings.new(ratios: [1.0_f32, 0.4_f32], min_triangles: 64),
    )
    runtime_asset.has_lods?.should be_true
    (runtime_asset.nodes[0].primitives[0].material.texture || fail "missing runtime texture").width.should eq(8)
  end

  it "exposes model import settings with platform overrides on GLTF::IMPORTER" do
    importer = Garnet::GLTF::IMPORTER
    keys = importer.settings_fields.map(&.key)
    keys.should contain("generate_lods")
    keys.should contain("lod_ratios")
    keys.should contain("max_triangles")
    keys.should contain("max_texture_size")
    keys.should contain("mipmaps")
    keys.should contain("preserve_uv_seams")

    validated = importer.validate_settings(JSON.parse(<<-SETTINGS))
      {
      "max_texture_size": 2048,
      "platforms": {
        "ios": {"max_texture_size": 1024, "max_triangles": 4000}
      }
      }
      SETTINGS
    ios = Garnet::Content::Importer.resolve_settings(validated, ["ios"])
    ios["max_texture_size"].as_i.should eq(1024)
    ios["max_triangles"].as_i.should eq(4000)

    desktop = Garnet::Content::Importer.resolve_settings(validated, ["desktop"])
    desktop["max_texture_size"].as_i.should eq(2048)
  end

  it "round-trips TANGENT and PBR maps through GLTF.write_glb" do
    mesh = G::Mesh3D.new(
      G::Stream(Float32).new([0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32]),
      G::Stream(UInt32).new([0_u32, 1_u32, 2_u32]),
      uvs: G::Stream(Float32).new([0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 1_f32]),
      normals: G::Stream(Float32).new([0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 1_f32]),
      tangents: G::Stream(Float32).new([1_f32, 0_f32, 0_f32, 1_f32, 1_f32, 0_f32, 0_f32, 1_f32, 1_f32, 0_f32, 0_f32, 1_f32]),
    )
    io = IO::Memory.new
    Garnet::GLTF.write_glb([G::Draw3D.new(mesh)], io)
    reloaded = Garnet::GLTF.load(Garnet::Content::MemorySource.new(io.to_slice))
    reloaded_t = reloaded.pose.draws.first.mesh.tangents || fail "missing reloaded tangents"
    orig_t = mesh.tangents || fail "missing orig tangents"
    reloaded_t.to_a.should eq(orig_t.to_a)
  end

  it "shares decoded GPU textures across GLB loads via texture_cache with mipmaps and 8x anisotropy" do
    raw = build_pbr_highpoly_glb
    decoder = SimplePNGDecoder.new
    cache = {} of String => G::Texture

    first = Garnet::GLTF.load(Garnet::Content::MemorySource.new(raw), decoder: decoder, texture_cache: cache)
    second = Garnet::GLTF.load(Garnet::Content::MemorySource.new(raw), decoder: decoder, texture_cache: cache)

    m1 = first.nodes[0].primitives[0].material
    m2 = second.nodes[0].primitives[0].material
    t1 = m1.texture || fail "missing first base texture"
    t2 = m2.texture || fail "missing second base texture"
    t1.resource.object_id.should eq(t2.resource.object_id)
    t1.resource.mipmaps?.should be_true
    m1.sampler.anisotropy.should eq(8)

    n1 = m1.physical.try(&.normal_map).try(&.texture) || fail "missing first normal map"
    n2 = m2.physical.try(&.normal_map).try(&.texture) || fail "missing second normal map"
    n1.resource.object_id.should eq(n2.resource.object_id)
    n1.resource.mipmaps?.should be_true
  end

  it "relinks embedded maps to a shared archive while preserving mesh and material bindings" do
    raw = build_pbr_highpoly_glb
    uris = (0...4).to_h { |i| {i, "map-#{i}.png"} }
    packed = Garnet::GLTF::Cooker.relink_images(raw, uris)
    packed.size.should be < raw.size
    image = G::PNG.encode(G::Image.new(4, 4, Bytes.new(64, 180_u8)))
    temp = File.tempname("maps", ".pak")
    Garnet::Content::Pak::Writer.open(temp) do |writer|
      uris.each_value { |uri| writer.add(uri, image) }
    end
    Garnet::Content::Pak.open(temp) do |pak|
      maps = uris.values.to_h { |uri| {uri, pak.source(uri)} }
      resolve = ->(uri : String) { maps[uri].as(Garnet::Content::Source) }
      cache = {} of String => G::Texture
      asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(packed),
        decoder: SimplePNGDecoder.new, resolve: resolve, texture_cache: cache)
      original = Garnet::GLTF.load(Garnet::Content::MemorySource.new(raw), decoder: SimplePNGDecoder.new)
      primitive = asset.nodes.first.primitives.first
      primitive.mesh.positions.to_a.should eq(original.nodes.first.primitives.first.mesh.positions.to_a)
      primitive.material.texture.try(&.resource.info.width).should eq(4)
      primitive.material.physical.try(&.normal_map).try(&.texture.resource.info.width).should eq(4)
      # A cache hit needs just the index, even after file access stops.
      pak.close
      again = Garnet::GLTF.load(Garnet::Content::MemorySource.new(packed),
        decoder: SimplePNGDecoder.new, resolve: resolve, texture_cache: cache)
      before = primitive.material.texture || fail "missing albedo"
      again.nodes.first.primitives.first.material.texture.try(&.resource).should be(before.resource)
    end
    expect_raises(Garnet::GLTF::Error, /image index/) { Garnet::GLTF::Cooker.relink_images(raw, {-1 => "map.png"}) }
  ensure
    File.delete?(temp) if temp
  end

  it "resolves cooked images for embedded colour and physical maps only on a cache miss" do
    source = Garnet::Content::MemorySource.new(build_pbr_highpoly_glb)
    image = G::Image.new(4, 4, Bytes.new(4 * 4 * 4, 180_u8))
    cooked = Garnet::Content::MemorySource.new(G::PNG.encode(image))
    hits = 0
    resolver = ->(_original : Garnet::Content::Source) : Garnet::Content::Source {
      hits += 1
      cooked
    }
    cache = {} of String => G::Texture
    2.times do
      asset = Garnet::GLTF.load(source, decoder: SimplePNGDecoder.new, texture_cache: cache, texture_source: resolver)
      material = asset.nodes.first.primitives.first.material
      material.texture.try(&.resource.info.width).should eq(4)
      normal = material.physical.try(&.normal_map).try(&.texture) || fail "missing normal map"
      normal.resource.info.width.should eq(4)
      normal.resource.info.color_space.linear?.should be_true
    end
    hits.should eq(cache.size)
  end

  it "backs embedded GLB PBR textures with FileSliceSource when loaded from a FileSource" do
    raw = build_pbr_highpoly_glb
    decoder = SimplePNGDecoder.new
    path = File.tempname("garnet-glb-slice", ".glb")
    begin
      File.write(path, raw)
      cache = {} of String => G::Texture
      loaded = Garnet::GLTF.load(Garnet::Content::FileSource.new(path), decoder: decoder, texture_cache: cache)
      mat = loaded.nodes[0].primitives[0].material
      albedo = mat.texture || fail "missing albedo texture"
      albedo.resource.source.should be_a(Garnet::Content::FileSliceSource)
      normal = mat.physical.try(&.normal_map).try(&.texture) || fail "missing normal map"
      normal.resource.source.should be_a(Garnet::Content::FileSliceSource)
      decoded = albedo.resource.source.as(Garnet::Content::Source).open do |io|
        (albedo.resource.decoder || fail "missing decoder").decode(io)
      end
      decoded.width.should eq(16)
      decoded.height.should eq(16)
      decoded.bytes[0].should eq(200_u8)
    ensure
      File.delete?(path)
    end
  end
end
