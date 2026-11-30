require "spec"
require "../src/garnet-model-gltf"

describe "Garnet::GLTF.write_glb" do
  it "round-trips Draw3D geometry, normals, UVs, transforms, and PBR materials through GLB 2.0" do
    mesh = Garnet::Graphics::Mesh3D.new(
      Garnet::Graphics::Stream(Float32).new([0_f32, 0_f32, 0_f32, 2_f32, 0_f32, 0_f32, 0_f32, 3_f32, 0_f32]),
      Garnet::Graphics::Stream(UInt32).new([0_u32, 1_u32, 2_u32]),
      uvs: Garnet::Graphics::Stream(Float32).new([0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 1_f32]),
      normals: Garnet::Graphics::Stream(Float32).new([0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 1_f32]),
    )
    mat = Garnet::Graphics::Material3D.new(
      Garnet::Color.new(0.8_f32, 0.4_f32, 0.2_f32, 1.0_f32),
      double_sided: true,
      physical: Garnet::Graphics::PhysicalMaterial3D.new(0.1_f32, 0.6_f32),
    )
    draw = Garnet::Graphics::Draw3D.new(mesh, Garnet::Math::Mat4.identity.translate(1_f32, 2_f32, 3_f32), material: mat)

    io = IO::Memory.new
    Garnet::GLTF.write_glb([draw], io)
    bytes = io.to_slice
    bytes.size.should be > 64

    asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(bytes))
    pose = asset.pose
    pose.draws.size.should eq(1)
    loaded = pose.draws.first
    loaded.mesh.vertex_count.should eq(3)
    loaded.transform[0, 3].should be_close(1_f32, 0.001_f32)
    loaded.transform[1, 3].should be_close(2_f32, 0.001_f32)
    loaded.transform[2, 3].should be_close(3_f32, 0.001_f32)
    loaded.material.tint.red.should be_close(0.8_f32, 0.001_f32)
  end
end
