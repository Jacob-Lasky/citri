require 'json'
require 'base64'

module Citri
  # A saved session (PromptCache#save_session): the K/V from offset 0, as the
  # target's transfer_kv writes a file, then each snapshot part of the live
  # state and of every checkpoint, then a JSON manifest, then FOOTER bytes
  # (MAGIC, the version, and the manifest's offset and length). The manifest
  # holds the engine's fingerprint, the cache key, the tokens, and each
  # snapshot's part sizes and metadata. Metadata is the engines' own small
  # values, kept in tagged JSON so that reading a file runs no code.
  module SessionFile
    MAGIC = 'CITRISES'.b
    VERSION = 1
    FOOTER = 28

    module_function

    def write(path, fingerprint:, key:, tokens:, kv:, live:, checkpoints:)
      temporary = "#{path}.#{Random.rand(1 << 64).to_s(16)}.tmp"
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |io|
        kv.call(io)
        at = io.size
        save = lambda do |snapshots|
          snapshots.map do |parts, meta|
            parts.each do |data|
              raise IOError, 'short session write' unless io.pwrite(data, at) == data.bytesize
              at += data.bytesize
            end
            {'sizes' => parts.map(&:bytesize), 'meta' => encode(meta)}
          end
        end
        manifest = {'version' => VERSION, 'fingerprint' => fingerprint, 'key' => key, 'tokens' => tokens,
                    'kv_bytes' => at, 'live' => save.call(live),
                    'checkpoints' => checkpoints.map { |position, snapshots| [position, save.call(snapshots)] }}
        json = JSON.generate(manifest)
        io.pwrite(json, at)
        io.pwrite(MAGIC + [VERSION, at, json.bytesize].pack('L<Q<Q<'), at + json.bytesize)
        io.flush
        io.fsync
      end
      File.rename(temporary, path)
      File.size(path)
    ensure
      File.unlink(temporary) if temporary && File.exist?(temporary)
    end

    # The manifest of an open session file, with each snapshot's parts read
    # back as [parts, meta] (live: and checkpoints:, by position).
    def read(io)
      size = io.size
      raise ArgumentError, 'not a session file' if size < FOOTER
      footer = io.pread(FOOTER, size - FOOTER)
      version, offset, length = footer.byteslice(MAGIC.bytesize..).unpack('L<Q<Q<')
      raise ArgumentError, 'not a session file' unless footer.start_with?(MAGIC) && offset + length + FOOTER == size
      raise ArgumentError, "unsupported session file version #{version}" unless version == VERSION
      manifest = JSON.parse(io.pread(length, offset))
      at = manifest.fetch('kv_bytes')
      load = lambda do |snapshots|
        snapshots.map do |snapshot|
          parts = snapshot.fetch('sizes').map do |bytes|
            data = io.pread(bytes, at)
            raise IOError, 'short session read' unless data.bytesize == bytes
            at += bytes
            data
          end
          [parts, decode(snapshot['meta'])]
        end
      end
      manifest.merge('live' => load.call(manifest.fetch('live')),
                     'checkpoints' => manifest.fetch('checkpoints').map { |position, snapshots| [position, load.call(snapshots)] })
    end

    # Plain JSON values stay as they are; strings, symbols and hashes are
    # tagged, so that each comes back as itself.
    def encode(value)
      case value
      when nil, true, false, Integer, Float then value
      when String then {'s' => Base64.strict_encode64(value)}
      when Symbol then {'y' => value.to_s}
      when Array then value.map { |v| encode(v) }
      when Hash then {'h' => value.map { |k, v| [encode(k), encode(v)] }}
      else raise ArgumentError, "a session cannot hold #{value.class}"
      end
    end

    def decode(value)
      case value
      when Array then value.map { |v| decode(v) }
      when Hash
        if value.key?('s') then Base64.strict_decode64(value['s'])
        elsif value.key?('y') then value['y'].to_sym
        elsif value.key?('h') then value['h'].to_h { |k, v| [decode(k), decode(v)] }
        else raise ArgumentError, 'invalid session metadata'
        end
      else value
      end
    end
  end
end
