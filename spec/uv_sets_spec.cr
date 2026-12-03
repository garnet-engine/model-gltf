require "spec"
require "../src/garnet-model-gltf"

private def uv_glb(uv_sets : Array(Int32)) : Bytes
  payload = IO::Memory.new
  [0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32].each { |v| payload.write_bytes(v, IO::ByteFormat::LittleEndian) }
  views = [%({"buffer":0,"byteOffset":0,"byteLength":36})]
  accessors = [%({"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"})]
  attributes = [%("POSITION":0)]
  uv_sets.each do |set|
    offset = payload.pos
    # Set n holds (n + vertex / 10, n + 0.5) so each set is recognizable.
    3.times do |vertex|
      payload.write_bytes(set.to_f32 + vertex.to_f32 / 10_f32, IO::ByteFormat::LittleEndian)
      payload.write_bytes(set.to_f32 + 0.5_f32, IO::ByteFormat::LittleEndian)
    end
    views << %({"buffer":0,"byteOffset":#{offset},"byteLength":24})
    accessors << %({"bufferView":#{views.size - 1},"componentType":5126,"count":3,"type":"VEC2"})
    attributes << %("TEXCOORD_#{set}":#{accessors.size - 1})
  end
  json = %({"asset":{"version":"2.0"},"buffers":[{"byteLength":#{payload.size}}],"bufferViews":[#{views.join(",")}],) +
         %("accessors":[#{accessors.join(",")}],"meshes":[{"primitives":[{"attributes":{#{attributes.join(",")}}}]}],"nodes":[{"mesh":0}]})
  json = json.ljust((json.bytesize + 3) & ~3)
  bin = payload.to_slice
  IO::Memory.new.tap do |io|
    io << "glTF"
    [2_u32, (28 + json.bytesize + bin.size).to_u32, json.bytesize.to_u32, 0x4e4f534a_u32].each do |value|
      io.write_bytes(value, IO::ByteFormat::LittleEndian)
    end
    io << json
    io.write_bytes(bin.size.to_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes(0x004e4942_u32, IO::ByteFormat::LittleEndian)
    io.write(bin)
  end.to_slice
end

private def expected_set(set : Int32) : Array(Float32)
  (0...3).flat_map { |vertex| [set.to_f32 + vertex.to_f32 / 10_f32, set.to_f32 + 0.5_f32] }
end

private def load_uv_asset(uv_sets : Array(Int32))
  Garnet::GLTF.load(Garnet::Content::MemorySource.new(uv_glb(uv_sets)))
end

describe "glTF UV sets" do
  it "loads TEXCOORD_1 into the mesh's second UV set" do
    mesh = load_uv_asset([0, 1]).pose.draws.first.mesh
    mesh.uv_set_count.should eq(2)
    mesh.uvs.try(&.to_a).should eq(expected_set(0))
    mesh.uv_set(1).try(&.to_a).should eq(expected_set(1))
    mesh.extra_uvs.size.should eq(1)
  end

  it "keeps a single UV set as before" do
    mesh = load_uv_asset([0]).pose.draws.first.mesh
    mesh.uv_set_count.should eq(1)
    mesh.extra_uvs.should be_empty
    load_uv_asset([] of Int32).pose.draws.first.mesh.uv_set_count.should eq(0)
  end

  it "skips sets past the mesh limit with a warning" do
    asset = load_uv_asset([0, 1, 2, 3, 4])
    mesh = asset.pose.draws.first.mesh
    mesh.uv_set_count.should eq(Garnet::Graphics::Mesh3D::MAX_UV_SETS)
    mesh.uv_set(3).try(&.to_a).should eq(expected_set(3))
    asset.warnings.should contain("UV sets past TEXCOORD_3 are skipped")
  end

  it "rejects UV sets that are not consecutive from TEXCOORD_0" do
    expect_raises(Garnet::GLTF::Error, /consecutively/) { load_uv_asset([1]) }
    expect_raises(Garnet::GLTF::Error, /consecutively/) { load_uv_asset([0, 2]) }
  end

  it "writes every UV set back out to GLB" do
    mesh = load_uv_asset([0, 1, 2]).pose.draws.first.mesh
    io = IO::Memory.new
    Garnet::GLTF.write_glb([Garnet::Graphics::Draw3D.new(mesh)], io)
    loaded = Garnet::GLTF.load(Garnet::Content::MemorySource.new(io.to_slice)).pose.draws.first.mesh
    loaded.uv_set_count.should eq(3)
    loaded.uv_set(1).try(&.to_a).should eq(expected_set(1))
    loaded.uv_set(2).try(&.to_a).should eq(expected_set(2))
  end
end
