require "json"
require "base64"
require "uri"
require "garnet-content"
require "garnet-model"
require "./garnet-model-gltf/*"

# GLB files are self-contained. `.gltf` documents usually reference external
# buffers that an artifact copy cannot resolve, so the default claims only
# `.glb`; track embedded `.gltf` files with `AssetDatabase#track(path, "model")`.
module Garnet::GLTF
  # The "model" importer for `.glb` files. It decodes textures with
  # `Graphics::ImageDecoder.default?` and, for a file on disk, finds
  # external images beside it. Its thumbnail is the model's meshes rendered
  # on the CPU (`Graphics::Thumbnail.render`).
  IMPORTER = Content::LoaderImporter(Model::Asset).new("model", [".glb"],
    version: 2,
    thumbnail: ->(source : Content::Source, _settings : JSON::Any) {
      Graphics::Thumbnail.render(import_asset(source).pose.draws(gpu_skinning: false)).as(Bytes?)
    }) { |source, _settings| import_asset(source) }

  # Loads *source* for the importer, resolving external URIs next to a
  # file source.
  def self.import_asset(source : Content::Source) : Model::Asset
    resolve = if source.is_a?(Content::FileSource)
                directory = File.dirname(source.path)
                ->(uri : String) { Content::FileSource.new(File.join(directory, URI.decode(uri))).as(Content::Source) }
              end
    load(source, resolve: resolve, decoder: Graphics::ImageDecoder.default?)
  end
end

Garnet::Content::Importer.register(Garnet::GLTF::IMPORTER)
