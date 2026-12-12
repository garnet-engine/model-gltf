require "json"
require "base64"
require "digest/sha256"
require "uri"
require "garnet-content"
require "garnet-model"
require "./garnet-model-gltf/*"

# GLB files are self-contained. `.gltf` documents usually reference external
# buffers that an artifact copy cannot resolve, so the default claims only
# `.glb`; track embedded `.gltf` files with `AssetDatabase#track(path, "model")`.
module Garnet::GLTF
  # The "model" importer for `.glb` files.
  #
  # Source `.glb` files stay untouched on disk at full fidelity. Import settings
  # (including per-platform `"platforms"` overrides for desktop, mobile, and web)
  # control non-destructive build-time cooking into `.garnet/artifacts/`:
  #
  # * `generate_lods` (default `true`): pre-computes UV-seam-safe QEM LOD chains
  #   for static primitives above `lod_min_triangles` and stores them in the
  #   cooked GLB (`extras.garnet_lods`).
  # * `lod_ratios` (default `"1.0,0.5,0.22,0.08"`): comma-separated descending
  #   triangle ratios for LOD0..LODn.
  # * `lod_min_triangles` (default `256`): primitives below this count skip LOD
  #   generation.
  # * `max_triangles` (default `0`): optional LOD0 triangle cap for constrained
  #   platforms (0 = keep full source geometry).
  # * `max_texture_size` (default `0`): optional max embedded texture dimension
  #   (0 = keep full source resolution; normal maps are re-normalized).
  # * `mipmaps` (default `true`): generate GPU/CPU mip chains on decoded PBR maps.
  # * `preserve_uv_seams` (default `true`): keep UV chart boundaries watertight
  #   during QEM decimation.
  class ModelImporter < Content::Importer
    DEFAULT_LOD_RATIOS = "1.0,0.5,0.22,0.08"

    def kind : String
      "model"
    end

    def extensions : Array(String)
      [".glb"]
    end

    def version : Int32
      3
    end

    def settings_fields : Array(Content::SettingField)
      [
        Content::SettingField.new("generate_lods", :boolean, JSON::Any.new(true), label: "Generate LODs"),
        Content::SettingField.new("lod_ratios", :string, JSON::Any.new(DEFAULT_LOD_RATIOS), label: "LOD ratios"),
        Content::SettingField.new("lod_min_triangles", :integer, JSON::Any.new(256_i64), label: "LOD min triangles",
          minimum: 16.0, maximum: 100000.0),
        Content::SettingField.new("max_triangles", :integer, JSON::Any.new(0_i64), label: "Max LOD0 triangles",
          minimum: 0.0, maximum: 2000000.0),
        Content::SettingField.new("max_texture_size", :integer, JSON::Any.new(0_i64), label: "Max texture size",
          minimum: 0.0, maximum: 16384.0),
        Content::SettingField.new("mipmaps", :boolean, JSON::Any.new(true), label: "Mipmaps"),
        Content::SettingField.new("preserve_uv_seams", :boolean, JSON::Any.new(true), label: "Preserve UV seams"),
      ]
    end

    def import(source : Content::Source, settings : JSON::Any, output : IO) : Nil
      resolved = complete_settings(Content::Importer.resolve_settings(settings, [] of String))
      # Validate source geometry/schema first
      GLTF.import_asset(source, resolved, generate_lods: false)

      encoded = source.open(&.getb_to_end)
      opts = GLTF.cook_options_from_settings(resolved)
      if opts.active? && encoded.size >= 20 && encoded[0, 4] == "glTF".to_slice
        cooked = Cooker.cook(encoded, opts, decoder: Graphics::ImageDecoder.default?)
        output.write(cooked)
      else
        output.write(encoded)
      end
    end

    def load(source : Content::Source, settings : JSON::Any = default_settings) : Model::Asset
      resolved = complete_settings(Content::Importer.resolve_settings(settings, [] of String))
      GLTF.import_asset(source, resolved)
    end

    def thumbnail(source : Content::Source, settings : JSON::Any) : Bytes?
      resolved = complete_settings(Content::Importer.resolve_settings(settings, [] of String))
      Graphics::Thumbnail.render(GLTF.import_asset(source, resolved, generate_lods: false).pose.draws(gpu_skinning: false))
    end
  end

  # The default "model" importer for `.glb` files.
  IMPORTER = ModelImporter.new

  # Builds `CookOptions` from model import *settings* JSON.
  def self.cook_options_from_settings(settings : JSON::Any) : CookOptions
    gen = settings["generate_lods"]?.try(&.as_bool?)
    gen = true if gen.nil?
    ratios = parse_lod_ratios(settings["lod_ratios"]?.try(&.as_s?) || ModelImporter::DEFAULT_LOD_RATIOS)
    min_tris = settings_int(settings, "lod_min_triangles", 256)
    max_tris = settings_int(settings, "max_triangles", 0)
    max_tex = settings_int(settings, "max_texture_size", 0)
    seams = settings["preserve_uv_seams"]?.try(&.as_bool?)
    seams = true if seams.nil?

    CookOptions.new(
      generate_lods: gen,
      lod_ratios: ratios,
      lod_min_triangles: min_tris,
      max_triangles: max_tris,
      max_texture_size: max_tex,
      preserve_uv_seams: seams,
    )
  end

  # Parses a comma-separated list of descending LOD triangle ratios (e.g. `"1.0,0.5,0.22,0.08"`).
  def self.parse_lod_ratios(text : String) : Array(Float32)
    parsed = text.split(',').compact_map do |part|
      v = part.strip.to_f32?
      v if v && v.finite? && v > 0_f32 && v <= 1_f32
    end
    return [1.0_f32, 0.5_f32, 0.22_f32, 0.08_f32] if parsed.empty?
    parsed.sort! { |left, right| right <=> left }
    parsed.unshift(1.0_f32) unless (parsed.first - 1.0_f32).abs < 1e-4_f32
    parsed
  end

  # Loads *source* for the importer, resolving external URIs next to a
  # file source and applying import *settings* (mipmaps, max_texture_size, LODs).
  def self.import_asset(source : Content::Source, settings : JSON::Any = IMPORTER.default_settings, *,
                        generate_lods : Bool? = nil,
                        texture_cache : Hash(String, Graphics::Texture)? = nil) : Model::Asset
    resolve = if source.is_a?(Content::FileSource)
                directory = File.dirname(source.path)
                ->(uri : String) { Content::FileSource.new(File.join(directory, URI.decode(uri))).as(Content::Source) }
              end
    opts = cook_options_from_settings(settings)
    mipmaps = settings["mipmaps"]?.try(&.as_bool?)
    mipmaps = true if mipmaps.nil?
    gen = generate_lods.nil? ? opts.generate_lods : generate_lods
    load(source, resolve: resolve, decoder: Graphics::ImageDecoder.default?,
      mipmaps: mipmaps, max_texture_size: opts.max_texture_size,
      generate_lods: gen, lod_settings: opts.to_lod_settings,
      texture_cache: texture_cache)
  end

  private def self.settings_int(settings : JSON::Any, key : String, default : Int32) : Int32
    settings[key]?.try { |v| v.as_i? || v.as_i64?.try(&.to_i) || v.as_f?.try(&.to_i) } || default
  end
end

Garnet::Content::Importer.register(Garnet::GLTF::IMPORTER)
