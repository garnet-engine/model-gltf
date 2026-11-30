require "json"
require "base64"
require "uri"
require "garnet-content"
require "garnet-model"
require "./garnet-model-gltf/*"

# GLB files are self-contained. `.gltf` documents usually reference external
# buffers that an artifact copy cannot resolve, so the default claims only
# `.glb`; track embedded `.gltf` files with `AssetDatabase#track(path, "model")`.
Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("model", [".glb"], Garnet::GLTF))
