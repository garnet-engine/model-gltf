require "spec"
require "base64"
require "../src/garnet-model-gltf"

private def le_bytes(& : IO ->) : Bytes
  io = IO::Memory.new
  yield io
  io.to_slice
end

# A triangle whose COLOR_0 accessor has *type*, *component* and the encoded
# *colors*.
private def colored_document(colors : Bytes, type : String, component : Int32, normalized : Bool = true) : String
  positions = le_bytes do |io|
    [0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32].each { |v| io.write_bytes(v, IO::ByteFormat::LittleEndian) }
  end
  data = IO::Memory.new
  data.write(positions)
  data.write(colors)
  <<-JSON
    {
      "asset":{"version":"2.0"},
      "buffers":[{"byteLength":#{data.size},"uri":"data:application/octet-stream;base64,#{Base64.strict_encode(data.to_slice)}"}],
      "bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":#{colors.size}}],
      "accessors":[
        {"bufferView":0,"count":3,"componentType":5126,"type":"VEC3"},
        {"bufferView":1,"count":3,"componentType":#{component},"type":"#{type}","normalized":#{normalized}}
      ],
      "meshes":[{"primitives":[{"attributes":{"POSITION":0,"COLOR_0":1}}]}],
      "nodes":[{"mesh":0}]
    }
    JSON
end

private def load_colors(document : String) : Array(Float32)?
  Garnet::GLTF.load(Garnet::Content::MemorySource.new(document.to_slice)).pose.draws.first.mesh.colors.try(&.to_a)
end

describe "glTF vertex colours" do
  it "reads float RGB COLOR_0 with opaque alpha" do
    colors = le_bytes { |io| [1_f32, 0_f32, 0_f32, 0_f32, 0.5_f32, 0_f32, 0_f32, 0_f32, 0.25_f32].each { |v| io.write_bytes(v, IO::ByteFormat::LittleEndian) } }
    load_colors(colored_document(colors, "VEC3", 5126, normalized: false)).should eq(
      [1_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0.5_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0.25_f32, 1_f32])
  end

  it "reads normalized unsigned byte and short RGBA COLOR_0" do
    bytes = Bytes[255, 0, 0, 255, 0, 255, 0, 51, 0, 0, 255, 0]
    load_colors(colored_document(bytes, "VEC4", 5121)).should eq(
      [1_f32, 0_f32, 0_f32, 1_f32, 0_f32, 1_f32, 0_f32, 0.2_f32, 0_f32, 0_f32, 1_f32, 0_f32])
    shorts = le_bytes { |io| [65535, 0, 0, 65535, 0, 65535, 0, 0, 0, 0, 65535, 65535].each { |v| io.write_bytes(v.to_u16, IO::ByteFormat::LittleEndian) } }
    load_colors(colored_document(shorts, "VEC4", 5123)).should eq(
      [1_f32, 0_f32, 0_f32, 1_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 0_f32, 1_f32, 1_f32])
    rgb = Bytes[255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0]
    load_colors(colored_document(rgb, "VEC3", 5121)).try(&.[3]).should eq(1_f32)
  end

  it "rejects COLOR_0 encodings outside the glTF profile" do
    bytes = Bytes.new(12, 255_u8)
    expect_raises(Garnet::GLTF::Error, "normalized unsigned byte or short") { load_colors(colored_document(bytes, "VEC4", 5121, normalized: false)) }
    expect_raises(Garnet::GLTF::Error, "normalized unsigned byte or short") { load_colors(colored_document(bytes, "VEC4", 5120)) }
    expect_raises(Garnet::GLTF::Error, "VEC3 or VEC4") { load_colors(colored_document(Bytes.new(6, 255_u8), "VEC2", 5121)) }
  end

  it "round-trips vertex colours through the writer" do
    positions = Garnet::Graphics::Stream(Float32).new([0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32])
    colors = [1_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0.5_f32, 0_f32, 0.25_f32, 0_f32, 0_f32, 1_f32, 0_f32]
    mesh = Garnet::Graphics::Mesh3D.new(positions, Garnet::Graphics::Stream(UInt32).new([0_u32, 1_u32, 2_u32]),
      colors: Garnet::Graphics::Stream(Float32).new(colors))
    io = IO::Memory.new
    Garnet::GLTF.write_glb([Garnet::Graphics::Draw3D.new(mesh)], io)
    Garnet::GLTF.load(Garnet::Content::MemorySource.new(io.to_slice)).pose.draws.first.mesh.colors.try(&.to_a).should eq(colors)
  end
end

describe "glTF texture coordinate sets" do
  it "samples base and physical textures through their glTF texCoord set" do
    data = le_bytes do |io|
      [0_f32, 0_f32, 0_f32, 1_f32, 0_f32, 0_f32, 0_f32, 1_f32, 0_f32].each { |v| io.write_bytes(v, IO::ByteFormat::LittleEndian) }
      12.times { |i| io.write_bytes(i.to_f32 / 12_f32, IO::ByteFormat::LittleEndian) }
    end
    document = <<-JSON
      {
        "asset":{"version":"2.0"},
        "buffers":[{"byteLength":84,"uri":"data:application/octet-stream;base64,#{Base64.strict_encode(data)}"}],
        "bufferViews":[{"buffer":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":24},{"buffer":0,"byteOffset":60,"byteLength":24}],
        "accessors":[
          {"bufferView":0,"count":3,"componentType":5126,"type":"VEC3"},
          {"bufferView":1,"count":3,"componentType":5126,"type":"VEC2"},
          {"bufferView":2,"count":3,"componentType":5126,"type":"VEC2"}
        ],
        "images":[{"uri":"map.png"}],
        "textures":[{"source":0}],
        "materials":[{
          "pbrMetallicRoughness":{"baseColorTexture":{"index":0,"texCoord":1}},
          "occlusionTexture":{"index":0,"texCoord":1},
          "normalTexture":{"index":0}
        }],
        "meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1,"TEXCOORD_1":2},"material":0}]}],
        "nodes":[{"mesh":0}]
      }
      JSON
    pixels = ->(_filename : String) { Garnet::Content::MemorySource.new(Bytes[128, 128, 255, 255]).as(Garnet::Content::Source) }
    decoder = Garnet::Graphics::RGBA8Decoder.new(Garnet::Graphics::ImageInfo.new(1, 1))
    asset = Garnet::GLTF.load(Garnet::Content::MemorySource.new(document.to_slice), resolve: pixels, decoder: decoder)
    draw = asset.pose.draws.first
    draw.mesh.uv_set_count.should eq(2)
    draw.material.uv_set.should eq(1)
    physical = draw.material.physical || raise "Expected a physical material"
    physical.occlusion_map.try(&.uv_set).should eq(1)
    physical.normal_map.try(&.uv_set).should eq(0)
    draw.material.physical_uv_sets.should eq(StaticArray[0_f32, 0_f32, 1_f32, 0_f32])

    expect_raises(Garnet::GLTF::Error, "TEXCOORD_0 to TEXCOORD_3") do
      Garnet::GLTF.load(Garnet::Content::MemorySource.new(document.sub(%("texCoord":1}}), %("texCoord":4}})).to_slice),
        resolve: pixels, decoder: decoder)
    end
  end
end
