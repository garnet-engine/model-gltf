require "./cooker"

module Garnet::GLTF
  class Cooker
    # Point images at package URIs without decoding them or rebuilding the
    # mesh. Drop trailing image-only views where this can be done without
    # renumbering any view or moving the geometry.
    def self.relink_images(encoded : Bytes, uris : Hash(Int32, String)) : Bytes
      return encoded if uris.empty?
      new(encoded, CookOptions.new, nil).relink_images(uris)
    end

    protected def relink_images(uris) : Bytes
      candidates = Set(Int32).new
      images = @doc["images"]?.try(&.as_a?) || raise Error.new("No GLB images to relink")
      uris.each do |index, uri|
        raise Error.new("Invalid image index #{index}") unless (0...images.size).includes?(index)
        raise Error.new("Empty image URI") if uri.empty?
        image = images[index].as_h
        image.delete("bufferView").try { |view| candidates << view.as_i }
        image.delete("mimeType")
        image["uri"] = JSON::Any.new(uri)
      end
      return encode_glb(@orig_bin) if candidates.empty?

      # Other images, sparse accessors and extensions may share a view.
      protect_views(JSON::Any.new(@doc), candidates)
      limit = @buffer_views.size
      while limit > 1 && candidates.includes?(limit - 1)
        limit -= 1
      end
      return encode_glb(@orig_bin) if limit == @buffer_views.size
      buffer = @doc["buffers"][0].as_h
      return encode_glb(@orig_bin) if buffer.has_key?("uri")
      remaining = @buffer_views.first(limit)
      length = remaining.max_of do |view|
        next 0_i64 if view["buffer"].as_i != 0
        (view["byteOffset"]?.try(&.as_i64) || 0_i64) + view["byteLength"].as_i64
      end
      return encode_glb(@orig_bin) unless 0 < length <= @orig_bin.size
      buffer["byteLength"] = JSON::Any.new(length)
      @doc["bufferViews"] = JSON::Any.new(remaining)
      encode_glb(@orig_bin[0, (length + 3) & ~3_i64])
    end

    private def protect_views(node : JSON::Any, candidates : Set(Int32)) : Nil
      if fields = node.as_h?
        fields["bufferView"]?.try(&.as_i?).try { |index| candidates.delete(index) }
        fields.each_value { |child| protect_views(child, candidates) }
      elsif items = node.as_a?
        items.each { |child| protect_views(child, candidates) }
      end
    end
  end
end
