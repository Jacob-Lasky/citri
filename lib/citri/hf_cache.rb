require 'fileutils'
require 'json'
require 'net/http'
require 'pathname'
require 'uri'

module Citri
  # Files of Hugging Face model repositories, kept in the Hugging Face hub
  # cache as llama.cpp and huggingface_hub keep them, so either can reuse the
  # other's downloads. A file is fetched as of the commit main points to; the
  # commit is looked up on each call, and the last one seen is used when the
  # Hub cannot be reached.
  #
  #   blobs/<content hash>                 the bytes, stored once
  #   snapshots/<commit>/<path> -> blob    each commit's view of the files
  #   refs/main                            the last commit main pointed to
  module HFCache
    PARTIAL = '.downloadInProgress'.freeze

    module_function

    # A mirror, named as llama.cpp names it (MODEL_ENDPOINT, else HF_ENDPOINT).
    def endpoint
      url = [ENV['MODEL_ENDPOINT'], ENV['HF_ENDPOINT']].find { |v| v.to_s != '' } || 'https://huggingface.co'
      url.chomp('/') + '/'
    end

    def root
      if (dir = ENV['HF_HUB_CACHE'] || ENV['HUGGINGFACE_HUB_CACHE']).to_s != '' then dir
      elsif ENV['HF_HOME'].to_s != '' then File.join(ENV['HF_HOME'], 'hub')
      elsif ENV['XDG_CACHE_HOME'].to_s != '' then File.join(ENV['XDG_CACHE_HOME'], 'huggingface', 'hub')
      else File.join(Dir.home, '.cache', 'huggingface', 'hub')
      end
    end

    # The local path of +path+ in +repo+ ("owner/name"), downloaded if needed.
    def fetch(repo, path)
      raise ArgumentError, "invalid repository: #{repo}" unless repo.match?(%r{\A[\w.-]+/[\w.-]+\z})
      raise ArgumentError, "invalid path: #{path}" if path.split('/').any? { |p| ['', '.', '..'].include?(p) }
      dir = File.join(root, "models--#{repo.sub('/', '--')}")
      commit = commit(repo, dir)
      final = File.join(dir, 'snapshots', commit, path)
      return final if File.exist?(final)
      raise IOError, "#{repo}/#{path} is not in the Hugging Face cache, and the Hub is unreachable" if offline?
      entry = tree(repo, commit).find { |f| f['path'] == path } or raise ArgumentError, "#{repo} has no #{path}"
      oid = entry.dig('lfs', 'oid') || entry.fetch('oid')
      blob = File.join(dir, 'blobs', oid)
      lock(dir, oid) do
        download("#{endpoint}#{repo}/resolve/#{commit}/#{path}", blob, entry.fetch('size'), path) unless File.exist?(blob)
        unless File.exist?(final)
          FileUtils.mkdir_p(File.dirname(final))
          File.symlink(relative(blob, File.dirname(final)), final)
        end
      end
      final
    end

    # The commit main points to now, or the last one seen when offline.
    def commit(repo, dir)
      (@commits ||= {})[repo] ||= resolve(repo, dir)
    end

    def resolve(repo, dir)
      ref = File.join(dir, 'refs', 'main')
      unless offline?
        begin
          main = get_json("api/models/#{repo}/refs").fetch('branches').find { |b| b['name'] == 'main' }
          commit = main&.fetch('targetCommit')
          if commit&.match?(/\A\h{40}\z/)
            FileUtils.mkdir_p(File.dirname(ref))
            File.write("#{ref}.tmp", commit)
            File.rename("#{ref}.tmp", ref)
            return commit
          end
        rescue SystemCallError, IOError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, Net::HTTPError, JSON::ParserError, KeyError => e
          warn "citri: cannot reach the Hugging Face Hub (#{e.message}); using the cache"
          @offline = true
        end
      end
      commit = File.read(ref).strip if File.file?(ref)
      raise IOError, "#{repo} is not in the Hugging Face cache, and the Hub is unreachable" unless commit&.match?(/\A\h{40}\z/)
      commit
    end

    def offline? = @offline || ENV['HF_HUB_OFFLINE'].to_s.match?(/\A(1|true|yes|on)\z/i)

    def tree(repo, commit)
      (@trees ||= {})[[repo, commit]] ||= get_json("api/models/#{repo}/tree/#{commit}?recursive=true")
    end

    def get_json(path)
      response = request(URI("#{endpoint}#{path}"))
      raise Net::HTTPError.new("#{response.code} for #{path}", response) unless response.is_a?(Net::HTTPSuccess)
      JSON.parse(response.body)
    end

    # HF_TOKEN goes only to the Hub; the signed CDN links it redirects to
    # carry their own authorization.
    def headers(uri)
      token = ENV['HF_TOKEN'].to_s
      token.empty? || uri.host != URI(endpoint).host ? {} : {'authorization' => "Bearer #{token}"}
    end

    def request(uri, extra = {}, &stream)
      5.times do
        location = nil
        Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https') do |http|
          http.request(Net::HTTP::Get.new(uri, headers(uri).merge(extra))) do |response|
            if response.is_a?(Net::HTTPRedirection)
              location = response['location']
            else
              stream ? stream.call(response) : response.read_body
              return response
            end
          end
        end
        uri = URI.join(uri.to_s, location)
      end
      raise IOError, "too many redirects for #{uri}"
    end

    # Downloads into a partial file next to the blob; an interrupted download
    # resumes from it.
    def download(url, blob, size, name)
      partial = blob + PARTIAL
      FileUtils.mkdir_p(File.dirname(blob))
      done = File.exist?(partial) ? File.size(partial) : 0
      done = 0 if done > size
      return File.rename(partial, blob) if done == size
      range = done.positive? ? {'range' => "bytes=#{done}-"} : {}
      reported = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      request(URI(url), range) do |response|
        unless response.is_a?(Net::HTTPSuccess)
          raise IOError, "#{response.code} downloading #{name}"
        end
        done = 0 unless response.is_a?(Net::HTTPPartialContent)
        File.open(partial, done.zero? ? 'wb' : 'ab') do |io|
          response.read_body do |chunk|
            io.write(chunk)
            done += chunk.bytesize
            now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            next if now - reported < 2 && done < size
            reported = now
            $stderr.printf("\rcitri: downloading %s: %.1f / %.1f GB", name, done / 1e9, size / 1e9)
          end
        end
      end
      $stderr.puts
      raise IOError, "#{name}: downloaded #{File.size(partial)} of #{size} bytes" unless File.size(partial) == size
      File.rename(partial, blob)
    end

    # The lock file huggingface_hub and llama.cpp also take for a blob.
    def lock(dir, oid)
      path = File.join(File.dirname(dir), '.locks', File.basename(dir), "#{oid}.lock")
      FileUtils.mkdir_p(File.dirname(path))
      File.open(path, File::RDWR | File::CREAT, 0o644) do |io|
        io.flock(File::LOCK_EX)
        yield
      end
    end

    def relative(target, from)
      Pathname(target).relative_path_from(Pathname(from)).to_s
    end
  end
end
