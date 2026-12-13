require "spec"
require "../src/garnet-model-gltf"

private def glb(json, payload)
  json = json.ljust((json.bytesize + 3) & ~3)
  IO::Memory.new.tap do |io|
    io << "glTF"
    [2_u32, (28 + json.bytesize + payload.size).to_u32, json.bytesize.to_u32, 0x4e4f534a_u32].each do |value|
      io.write_bytes(value, IO::ByteFormat::LittleEndian)
    end
    io << json
    io.write_bytes(payload.size.to_u32, IO::ByteFormat::LittleEndian)
    io.write_bytes(0x004e4942_u32, IO::ByteFormat::LittleEndian)
    io.write(payload)
  end.to_slice
end

describe Garnet::GLTF do
  it "loads normalized joint weights and a local animation clip into the shared GPU pose" do
    payload = IO::Memory.new
    order = IO::ByteFormat::LittleEndian
    [0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32].each { |v| payload.write_bytes(v, order) }
    payload.write(Bytes.new(12, 0_u8))
    payload.write(Bytes[255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0])
    [0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 2_f32, 0_f32, 0_f32].each { |v| payload.write_bytes(v, order) }
    document = <<-JSON
      {
        "asset": {"version": "2.0"},
        "buffers": [{"byteLength": 92, "uri": "data:application/octet-stream;base64,#{Base64.strict_encode(payload.to_slice)}"}],
        "bufferViews": [
          {"buffer": 0, "byteLength": 36},
          {"buffer": 0, "byteOffset": 36, "byteLength": 12},
          {"buffer": 0, "byteOffset": 48, "byteLength": 12},
          {"buffer": 0, "byteOffset": 60, "byteLength": 8},
          {"buffer": 0, "byteOffset": 68, "byteLength": 24}
        ],
        "accessors": [
          {"bufferView": 0, "count": 3, "componentType": 5126, "type": "VEC3"},
          {"bufferView": 1, "count": 3, "componentType": 5121, "type": "VEC4"},
          {"bufferView": 2, "count": 3, "componentType": 5121, "type": "VEC4", "normalized": true},
          {"bufferView": 3, "count": 2, "componentType": 5126, "type": "SCALAR"},
          {"bufferView": 4, "count": 2, "componentType": 5126, "type": "VEC3"}
        ],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "JOINTS_0": 1, "WEIGHTS_0": 2}}]}],
        "skins": [{"joints": [1]}],
        "nodes": [{"mesh": 0, "skin": 0}, {"name": "joint"}],
        "animations": [{"samplers": [{"input": 3, "output": 4}], "channels": [{"sampler": 0, "target": {"node": 1, "path": "translation"}}]}]
      }
      JSON
    asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(document.to_slice))
    importer = Garnet::Content::Importer.default?("model").should_not be_nil
    importer.extensions.should eq([".glb"])
    importer.import(Garnet::Content::MemorySource.new(document.to_slice), importer.default_settings, IO::Memory.new)
    thumbnail = importer.thumbnail(Garnet::Content::MemorySource.new(document.to_slice), importer.default_settings) || fail "No thumbnail"
    image = Garnet::Graphics::Thumbnail.decode(thumbnail) || fail "Not a thumbnail"
    {image.width, image.height}.should eq({Garnet::Graphics::Thumbnail::SIZE, Garnet::Graphics::Thumbnail::SIZE})
    image.bytes.each_slice(4).any? { |pixel| pixel[3] == 255 }.should be_true
    pose = asset.pose(0.5.seconds, clip: asset.clips.first)
    pose.draws.first.skin.not_nil!.packed_matrices[12].should eq(1_f32)
    pose.joint_matrix(1)[0, 3].should eq(1_f32)
  end

  it "imports embedded strided geometry and parent transforms from a GLB" do
    mesh = IO::Memory.new
    [0_f32, 0_f32, 0_f32, 999_f32, 1_f32, 0_f32, 0_f32, 999_f32, 0_f32, 1_f32, 0_f32, 999_f32].each do |v|
      mesh.write_bytes(v, IO::ByteFormat::LittleEndian)
    end
    mesh.write(Bytes[0, 1, 2, 0])
    document = <<-JSON
      {
        "asset": {"version": "2.0"},
        "buffers": [{"byteLength": 51}],
        "bufferViews": [
          {"buffer": 0, "byteLength": 48, "byteStride": 16},
          {"buffer": 0, "byteOffset": 48, "byteLength": 3}
        ],
        "accessors": [
          {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
          {"bufferView": 1, "componentType": 5121, "count": 3, "type": "SCALAR"}
        ],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1}]}],
        "scenes": [{"nodes": [1]}],
        "nodes": [{"name": "part", "mesh": 0, "translation": [1, 0, 0]}, {"children": [0], "translation": [0, 2, 0]}]
      }
      JSON
    model = Garnet::GLTF.load(Garnet::Content::MemorySource.new(glb(document, mesh.to_slice)))
    item = model.pose.draws.first
    item.mesh.positions.to_a.should eq([0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32])
    item.mesh.indices.to_a.should eq([0_u32, 1_u32, 2_u32])
    item.transform.transform(0_f32, 0_f32, 0_f32).should eq({1_f32, 2_f32, 0_f32, 1_f32})
  end

  it "rejects an accessor that overruns its declared view" do
    invalid = %({"asset":{"version":"2.0"},"buffers":[{"byteLength":4}],"bufferViews":[{"buffer":0,"byteLength":4}],"accessors":[{"bufferView":0,"type":"VEC3","componentType":5126,"count":2}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],"nodes":[{"mesh":0}]})
    expect_raises(Garnet::GLTF::Error, /accessor.*view/i) do
      Garnet::GLTF.load(Garnet::Content::MemorySource.new(glb(invalid, Bytes[0, 0, 0, 0])))
    end
  end
end

it "samples multiple glTF morph weights and blends with the authored fit" do
  data = IO::Memory.new
  [
    [0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32],
    [2_f32, 0_f32, 0_f32, 2_f32, 0_f32, 0_f32, 2_f32, 0_f32, 0_f32],
    [0_f32, 4_f32, 0_f32, 0_f32, 4_f32, 0_f32, 0_f32, 4_f32, 0_f32],
    [0_f32, 1_f32],
    [0_f32, 0_f32, 1_f32, 0.5_f32],
  ].flatten.each { |value| data.write_bytes(value, IO::ByteFormat::LittleEndian) }
  source = <<-JSON
    {
      "asset":{"version":"2.0"},
      "buffers":[{"byteLength":132,"uri":"data:application/octet-stream;base64,#{Base64.strict_encode(data.to_slice)}"}],
      "bufferViews":[
        {"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":36},
        {"buffer":0,"byteOffset":72,"byteLength":36},{"buffer":0,"byteOffset":108,"byteLength":8},
        {"buffer":0,"byteOffset":116,"byteLength":16}],
      "accessors":[
        {"bufferView":0,"count":3,"componentType":5126,"type":"VEC3"},
        {"bufferView":1,"count":3,"componentType":5126,"type":"VEC3"},
        {"bufferView":2,"count":3,"componentType":5126,"type":"VEC3"},
        {"bufferView":3,"count":2,"componentType":5126,"type":"SCALAR"},
        {"bufferView":4,"count":4,"componentType":5126,"type":"SCALAR"}],
      "meshes":[{"primitives":[{"attributes":{"POSITION":0},"targets":[{"POSITION":1},{"POSITION":2}]}]}],
      "nodes":[{"mesh":0,"weights":[0.25,0.0]}],
      "animations":[{"samplers":[{"input":3,"output":4}],"channels":[{"sampler":0,"target":{"node":0,"path":"weights"}}]}]
    }
    JSON
  asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(source.to_slice))
  rest = asset.pose
  rest.draws.first.morph_weights.should eq([0.25_f32, 0_f32])
  rest.draws(gpu_morphs: false).first.mesh.positions.to_a[0, 3].should eq([0.5_f32, 0_f32, 0_f32])
  animated = asset.pose(0.5.seconds, clip: asset.clips.first)
  animated.draws.first.morph_weights.should eq([0.5_f32, 0.25_f32])
  animated.draws(gpu_morphs: false).first.mesh.positions.to_a[0, 3].should eq([1_f32, 1_f32, 0_f32])
  rest.blend(animated, 0.5_f32).draws.first.morph_weights.should eq([0.375_f32, 0.125_f32])
  rest.blend(animated, 0.5_f32).draws(gpu_morphs: false).first.mesh.positions.to_a[0, 3].should eq([0.75_f32, 0.5_f32, 0_f32])
  asset.warnings.should be_empty
end

it "retains optional material factors, UV slots and encoded maps without decoding them" do
  data = IO::Memory.new
  [0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32].each do |value|
    data.write_bytes(value, IO::ByteFormat::LittleEndian)
  end
  document = <<-JSON
    {
      "asset":{"version":"2.0"},
      "buffers":[{"byteLength":36,"uri":"data:application/octet-stream;base64,#{Base64.strict_encode(data.to_slice)}"}],
      "bufferViews":[{"buffer":0,"byteLength":36}],
      "accessors":[{"bufferView":0,"count":3,"componentType":5126,"type":"VEC3"}],
      "images":[{"uri":"normal.png"}],
      "textures":[{"source":0,"sampler":0}],
      "samplers":[{"wrapS":33071,"magFilter":9728,"minFilter":9987}],
      "materials":[{
        "name":"Painted steel",
        "pbrMetallicRoughness":{"metallicFactor":0.7,"roughnessFactor":0.25},
        "emissiveFactor":[0.1,0.2,0.3],
        "normalTexture":{"index":0,"texCoord":1,"scale":0.8}
      }],
      "meshes":[{"primitives":[{"attributes":{"POSITION":0},"material":0}]}],
      "nodes":[{"mesh":0}]
    }
    JSON
  resolved = [] of String
  resolver = ->(name : String) do
    resolved << name
    Garnet::Content::MemorySource.new(Bytes[123]).as(Garnet::Content::Source)
  end
  asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(document.to_slice), resolve: resolver)
  inputs = asset.nodes.first.primitives.first.surface_inputs.not_nil!
  inputs.name.should eq("Painted steel")
  physical = asset.pose.draws.first.material.physical.not_nil!
  physical.metallic.should be_close(0.7_f32, 0.00001_f32)
  physical.roughness.should eq(0.25_f32)
  physical.emission.green.should be_close(0.2_f32, 0.00001_f32)
  inputs.metallic.should be_close(0.7_f32, 0.00001_f32)
  inputs.roughness.should eq(0.25_f32)
  normal = inputs.normal_texture.not_nil!
  normal.tex_coord.should eq(1)
  normal.sampler.wrap_u.clamp?.should be_true
  normal.sampler.mag.nearest?.should be_true
  normal.sampler.min.linear?.should be_true
  normal.sampler.mip.linear?.should be_true
  normal.sampler.anisotropy.should eq(8)
  inputs.normal_scale.should be_close(0.8_f32, 0.00001_f32)
  resolved.should be_empty
  normal.source.open { |io| io.read_byte }.should eq(123_u8)
  resolved.should eq(["normal.png"])

  compatible = document.sub(%("texCoord":1), %("texCoord":0))
    .sub(%("type":"VEC3"}]), %("type":"VEC3"},{"bufferView":0,"count":3,"componentType":5126,"type":"VEC2"}]))
    .sub(%("POSITION":0), %("POSITION":0,"TEXCOORD_0":1))
  pixels = ->(_filename : String) { Garnet::Content::MemorySource.new(Bytes[128, 128, 255, 255]).as(Garnet::Content::Source) }
  decoder = Garnet::Graphics::RGBA8Decoder.new(Garnet::Graphics::ImageInfo.new(1, 1))
  textured = Garnet::GLTF.load(Garnet::Content::MemorySource.new(compatible.to_slice), resolve: pixels, decoder: decoder)
  material = textured.pose.draws.first.material.physical.not_nil!
  map = material.normal_map || fail "Expected a normal map"
  map.texture.resource.info.color_space.linear?.should be_true
  map.texture.resource.mipmaps?.should be_true
  material.normal_scale.should be_close(0.8_f32, 0.00001_f32)
end

it "roots glTF errors in Garnet::Error" do
  Garnet::GLTF::Error.new.should be_a(Garnet::Error)
end
