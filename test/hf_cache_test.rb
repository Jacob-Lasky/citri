require 'minitest/autorun'
require 'digest'
require 'json'
require 'tmpdir'
require 'webrick'
require_relative '../lib/citri/hf_cache'

class HFCacheTest < Minitest::Test
  COMMIT = 'a' * 40
  DATA = Random.new(1).bytes(300_000)

  # A Hub with one repository and one file; it can stop sending after a
  # given byte, as an interrupted download does.
  def setup
    @dir = Dir.mktmpdir('citri-hf-')
    @requests = []
    @cut = nil
    @server = WEBrick::HTTPServer.new(Port: 0, BindAddress: '127.0.0.1', Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    @server.mount_proc('/api/models/o/r/refs') { |_, res| res.body = JSON.generate(branches: [{name: 'main', targetCommit: COMMIT}]) }
    @server.mount_proc("/api/models/o/r/tree/#{COMMIT}") do |_, res|
      res.body = JSON.generate([{type: 'file', path: 'sub/w.gguf', size: DATA.bytesize, oid: 'b' * 40,
                                 lfs: {oid: Digest::SHA256.hexdigest(DATA), size: DATA.bytesize}}])
    end
    @server.mount_proc("/o/r/resolve/#{COMMIT}/sub/w.gguf") do |req, res|
      @requests << req['range']
      first = req['range'].to_s[/bytes=(\d+)-/, 1].to_i
      res.status = 206 if first.positive?
      body = DATA.byteslice(first..)
      body = body.byteslice(0, @cut - first) if @cut
      res.body = body
    end
    @thread = Thread.new { @server.start }
    @env = ENV.to_h
    ENV['HF_HUB_CACHE'] = @dir
    ENV['HF_ENDPOINT'] = "http://127.0.0.1:#{@server.config[:Port]}"
    ENV.delete('HF_HUB_OFFLINE')
    Citri::HFCache.instance_variable_set(:@commits, nil)
    Citri::HFCache.instance_variable_set(:@trees, nil)
    Citri::HFCache.instance_variable_set(:@offline, nil)
  end

  def teardown
    @server.shutdown
    @thread.join
    ENV.replace(@env)
    FileUtils.rm_rf(@dir)
  end

  def fetch = Citri::HFCache.fetch('o/r', 'sub/w.gguf')

  def test_download_stores_blob_snapshot_and_ref
    path = fetch
    repo = File.join(@dir, 'models--o--r')
    assert_equal File.join(repo, 'snapshots', COMMIT, 'sub/w.gguf'), path
    assert_equal DATA, File.binread(path)
    assert File.symlink?(path)
    assert_equal File.join(repo, 'blobs', Digest::SHA256.hexdigest(DATA)), File.realpath(path)
    assert_equal COMMIT, File.read(File.join(repo, 'refs', 'main'))
  end

  def test_cached_file_is_not_downloaded_again
    fetch
    Citri::HFCache.instance_variable_set(:@commits, nil)
    fetch
    assert_equal [nil], @requests
  end

  def test_interrupted_download_resumes
    @cut = 100_000
    assert_raises(IOError) { fetch }
    partial = Dir[File.join(@dir, 'models--o--r', 'blobs', '*' + Citri::HFCache::PARTIAL)]
    assert_equal [100_000], partial.map { |f| File.size(f) }
    @cut = nil
    assert_equal DATA, File.binread(fetch)
    assert_equal [nil, 'bytes=100000-'], @requests
  end

  def test_offline_uses_the_cache
    fetch
    Citri::HFCache.instance_variable_set(:@commits, nil)
    ENV['HF_HUB_OFFLINE'] = '1'
    assert_equal DATA, File.binread(fetch)
    assert_raises(IOError) { Citri::HFCache.fetch('o/other', 'x.gguf') }
  end
end
