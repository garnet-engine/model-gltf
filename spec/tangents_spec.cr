require "spec"
require "../src/garnet-model-gltf"

private def tangent_glb : Bytes
  payload = IO::Memory.new
  [0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32].each { |val| payload.write_bytes(val, IO::ByteFormat::LittleEndian) }
  tan_offset = payload.pos
  [1_f32, 0_f32, 0_f32, 1_f32, 0_f32, 1_f32, 0_f32, -1_f32, 0_f32, 0_f32, 1_f32, 1_f32].each { |val| payload.write_bytes(val, IO::ByteFormat::LittleEndian) }
  json = %({"asset":{"version":"2.0"},"buffers":[{"byteLength":#{payload.size}}],) +
         %("bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36},{"buffer":0,"byteOffset":#{tan_offset},"byteLength":48}],) +
         %("accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},{"bufferView":1,"componentType":5126,"count":3,"type":"VEC4"}],) +
         %("meshes":[{"primitives":[{"attributes":{"POSITION":0,"TANGENT":1}}]}],"nodes":[{"mesh":0}]})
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

describe "glTF TANGENT attribute" do
  it "loads VEC4 TANGENT attributes into Mesh3D#tangents without warnings" do
    asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(tangent_glb))
    asset.warnings.should be_empty
    mesh = asset.pose.draws.first.mesh
    mesh.tangents.try(&.to_a).should eq([
      1_f32, 0_f32, 0_f32, 1_f32,
      0_f32, 1_f32, 0_f32, -1_f32,
      0_f32, 0_f32, 1_f32, 1_f32,
    ])
  end
end
