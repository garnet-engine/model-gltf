# Garnet glTF importer

`require "garnet-model-gltf"` decodes glTF 2.0 and GLB into
`Garnet::Model::Asset`. Positions, UVs, normals, indices, node transforms,
base color textures, skins and animation share the procedural model API.
Up to four UV sets load per primitive: `TEXCOORD_0` into `mesh.uvs` and
`TEXCOORD_1` onward into `mesh.extra_uvs` (read with `mesh.uv_set(n)`).
Sets past the limit are skipped with a warning, and sets not numbered
consecutively from `TEXCOORD_0` are an error. `write_glb` writes every set
back out. A texture's glTF `texCoord` becomes its `Material3D#uv_set` or
`MaterialMap3D#uv_set`, so an occlusion texture on `texCoord: 1` (a baked
lightmap) samples the second set on every renderer.
`COLOR_0` (RGB or RGBA; float, or normalized unsigned byte or short) loads
into `mesh.colors` as linear RGBA, with opaque alpha for RGB, and multiplies
into the material colour. `write_glb` writes it back out; `COLOR_1` onward is
skipped with a warning.
The importer reads interleaved and sparse accessors. It bakes default morph
weights once and samples animated position and normal morphs before
skinning. Clip fades blend morph weights and joint transforms together.

```crystal
require "garnet-model-gltf"
require "garnet-graphics-stb"

source = Garnet::Content::FileSource.new("prop.glb")
asset = Garnet::GLTF.load(source, decoder: Garnet::Graphics::STBDecoder.new)
```

Requiring the shard registers a default `"model"` importer for `.glb`
(`GLTF::IMPORTER`, see [content](../content/README.md#default-importers)).
It decodes textures with `Graphics::ImageDecoder.default?` (set by
`garnet-graphics-stb`), resolves external images next to the file, and
makes thumbnails by rendering the model's meshes on the CPU
(`Graphics::Thumbnail.render`). `.gltf` files
usually reference external buffers, so track embedded ones explicitly with
`database.track(path, "model")`.

Embedded image bytes and external references use the caller's decoder.
Pass `resolve: Proc(String, Garnet::Content::Source)` for external URIs.
The caller owns the dependency namespace, so loading from an archive or
bundle works through the same interface. Unsupported required extensions
produce errors. Handled omissions are reported in `asset.warnings`.
The built-in material shades base color, metallic and roughness factors,
and emissive color and strength. It supports cutout, blended alpha, and
unlit materials. With an image decoder, it binds untransformed normal, metallic/roughness, occlusion, and emissive textures using their
authored samplers and UV sets (`TEXCOORD_0` to `TEXCOORD_3`). Data maps remain linear and emissive images use sRGB.
`primitive.surface_inputs` retains the encoded references, UV sets and
transforms for other material pipelines.

The binary layout and accessor conventions follow the
[Khronos glTF 2.0 specification](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html).

## Build-Time Cooking, LOD Chains & Texture Downscaling

Source `.glb` files stay untouched on disk at full fidelity. `GLTF::IMPORTER` (`ModelImporter`) supports per-asset and per-platform (`"platforms"`) import settings in `.glb.garnet.json` sidecars to cook derived `.glb` artifacts into `.garnet/artifacts/` via `GLTF::Cooker`:

| Setting | Default | Effect |
| --- | --- | --- |
| `generate_lods` | `true` | Embeds pre-computed UV-seam-safe QEM LOD tiers in `primitive.extras.garnet_lods` |
| `lod_ratios` | `"1.0,0.5,0.22,0.08"` | Comma-separated descending triangle ratios |
| `lod_min_triangles` | `256` | Minimum triangle count to generate LOD tiers |
| `max_triangles` | `0` | Optional LOD0 triangle cap for mobile/web overrides (0 = keep full source) |
| `max_texture_size` | `0` | Optional max embedded PBR texture dimension (normal maps are re-normalized; 0 = original) |
| `mipmaps` | `true` | Enables mipmap chains and trilinear filtering on decoded PBR textures |
| `preserve_uv_seams` | `true` | Keeps UV chart boundaries watertight during QEM decimation |

`GLTF.load` reads pre-cooked `garnet_lods` automatically with zero runtime decimation cost, and also accepts `mipmaps:`, `max_texture_size:`, `generate_lods:`, and `lod_settings:` for non-destructive on-demand optimization at runtime.

Use the optional `texture_source:` callback to feed the decoder a precomputed
image, such as a KTX2 entry in a Garnet asset pack. It accepts the original
`Garnet::Content::Source` for an embedded or external image and returns a
replacement source, or the original source for a fallback. The loader still
applies glTF colour spaces and texture limits. Texture cache hits skip the
callback. Keep the cache scoped to one resolver and one target format.

For a player package, `GLTF::Cooker.relink_images(glb_bytes, uris)` accepts
a hash of image indices to new URIs. Pass the resulting GLB to `GLTF.load`
with a `resolve:` callback that looks up those names in the package. The
cooker preserves the original mesh and material bindings. It can trim
unreferenced images at the end of the binary buffer without changing
indices. A cached texture from a `PakSource` uses the archive index's
digest, so loading another copy of the same asset skips the image read.
