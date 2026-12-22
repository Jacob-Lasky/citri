require 'minitest/autorun'
require_relative '../lib/citri/prompt_cache'

class PromptCacheTest < Minitest::Test
  # The smallest engine: bind keeps one target; prefill writes its rows.
  class Cache < Citri::PromptCache
    def initialize(target, capacity = 1 << 20, **options)
      super(capacity, **options)
      @fake = target
    end

    private

    def bind(*) = @target ||= @fake

    def prefill_segment(ids, pos, stop, timings)
      @target.prefill(ids.slice(pos, stop-pos)) { |_, n| timings&.advance_prompt(n) }
    end
  end

  # Position-indexed attention rows and recurrent state, which can rewind
  # only to a saved boundary. Snapshots hold the position and the token sum.
  class Target
    attr_reader :tokens
    def initialize
      @tokens, @rows = [], []
    end
    def position = @tokens.size
    def state_bytes = 16
    def kv_bytes(n) = n*8
    def snapshot = [[[position,@tokens.sum].pack('Q2')],@tokens.last]

    def prefill(ids)
      pos = position
      @rows[pos,ids.size] = ids
      @tokens.concat(ids)
      yield pos,ids.size
    end

    def rewind(n,saved)
      @tokens.slice!(n..)
      raise 'wrong KV' unless @tokens == @rows.first(n)
      raise 'wrong checkpoint' unless n.zero? || saved == snapshot
    end

    def transfer_kv(n,kv,stored_tokens=nil)
      if kv.is_a?(Array)
        stored_tokens ? @rows = kv.first(n) : kv.concat(@rows.first(n))
      elsif stored_tokens
        raise 'unexpected named file' if File.exist?(kv.path)
        raise 'wrong size' unless kv.size == kv_bytes(stored_tokens)
        @rows = kv.pread(kv_bytes(n),0).unpack('Q*')
      else
        kv.pwrite(@rows.first(n).pack('Q*'),0)
      end
    end
  end

  def cache(target = Target.new, storage: :file, **options) = Cache.new(target, storage: storage, **options)

  def warm(c,key,ids,reuse:true)
    c.generate(ids,0,sampling:nil,seed:1,reuse:reuse,key:key)
    c.cached_tokens
  end

  def each_storage
    [:file,:ram].each do |storage|
      c = yield storage
    ensure
      c&.close
    end
  end

  def test_live_session_rewinds_and_extends_without_spilling_kv
    target = Target.new
    def target.transfer_kv(*) = raise('unexpected KV transfer')
    c = cache(target)
    assert_equal 0,warm(c,'a',[1,2,3])
    target.prefill([3,4,5]) {} # Simulate decoding past the prompt checkpoint.
    assert_equal 2,warm(c,'a',[1,2,3,4,6,7])
    assert_equal 5,warm(c,'a',[1,2,3,4,6,7,8])
  ensure
    c&.close
  end

  def test_four_sessions_restore_exact_rows_and_evict_the_least_recently_used
    each_storage do |storage|
      c = cache(storage: storage)
      %w[A B C D].each { |k| assert_equal 0,warm(c,k,[1,k.ord,3]) }
      assert_equal 2,warm(c,'A',[1,'A'.ord,9])
      assert_equal 0,warm(c,'E',[1,'E'.ord,3])
      assert_equal 2,warm(c,'C',[1,'C'.ord,3])
      assert_equal 0,warm(c,'B',[1,'B'.ord,3])
      c
    end
  end

  def test_session_eviction_and_close
    c = cache(sessions:3)
    %w[a b c].each { |k| assert_equal 0,warm(c,k,[1,k.ord,3]) }
    parked = c.instance_variable_get(:@parked)
    a,b = parked.map(&:kv)
    assert_equal 2,warm(c,'a',[1,97,4])
    assert a.closed?
    refute b.closed?
    assert_equal 0,warm(c,'d',[5,6,7])
    assert b.closed?
    assert_equal 0,warm(c,'b',[1,98,3])
    files = parked.map(&:kv)
    c.close
    assert files.all?(&:closed?)
  end

  def test_branch_uses_valid_checkpoint_and_discards_abandoned_suffix
    each_storage do |storage|
      c = cache(storage: storage)
      ids = (0...17000).to_a
      assert_equal 0,warm(c,nil,ids)
      edit = ids.dup
      edit[12000] = -1
      assert_equal 8192,warm(c,nil,edit)
      assert_equal edit.size-1,warm(c,nil,edit)
      assert_equal 0,warm(c,nil,edit,reuse:false)
      c
    end
  end

  def test_shared_checkpoint_survives_unkeyed_branch
    each_storage do |storage|
      c = cache(storage: storage, sessions:2)
      a = Array.new(20000,1)
      b = Array.new(20000,2)
      b[0,9000] = a.first(9000)
      assert_equal 0,warm(c,nil,a)
      assert_equal 8192,warm(c,nil,b)
      assert_equal 19999,warm(c,nil,a)
      assert_equal 19999,warm(c,nil,b)
      assert_equal 8192,warm(c,nil,a.first(10000))
      c
    end
  end

  def test_partial_resume_keeps_parked_tail_for_full_return
    each_storage do |storage|
      c = cache(storage: storage, sessions: 4)
      a = Array.new(20000,1)
      b = Array.new(20000,2)
      assert_equal 0,warm(c,nil,a)
      assert_equal 0,warm(c,nil,b)
      # Shorter branch sharing a prefix partially resumes parked a...
      assert_equal 8192,warm(c,nil,a.first(10000))
      assert_equal 19999,warm(c,nil,b)
      # ...and the full a history must still hit, not re-prefill.
      assert_equal 19999,warm(c,nil,a)
      c
    end
  end

  def test_zero_host_budget_retains_only_live_state
    each_storage do |storage|
      c = cache(storage: storage, ram_mib:0)
      assert_equal 0,warm(c,'A',[1,2,3])
      assert_equal 2,warm(c,'A',[1,2,3,4])
      assert_equal 0,warm(c,'B',[1,2,3])
      assert_equal 0,warm(c,'A',[1,2,3])
      c
    end
  end

  def test_parked_kv_counts_toward_budget
    c = cache(ram_mib:1)
    ids = Array.new(40000,1)
    %w[a b c].each { |k| assert_equal 0,warm(c,k,ids) }
    assert_equal ['b'],c.instance_variable_get(:@parked).map(&:key)
    assert_equal 39999,warm(c,'b',ids)
    assert_equal 0,warm(c,'a',ids)
  ensure
    c&.close
  end

  def test_automatic_restore_of_a_parked_unkeyed_sequence
    each_storage do |storage|
      c = cache(storage: storage)
      assert_equal 0,warm(c,nil,[1,2,3,4])
      assert_equal 0,warm(c,nil,[5,6,7,8])
      assert_equal 3,warm(c,nil,[1,2,3,9])
      c
    end
  end

  def test_file_is_unlinked_and_slots_are_reused
    spill = Citri::SpillFile.new(8)
    assert_empty Dir.glob(File.join(Dir.tmpdir, "citri-#{Process.pid}-*"))
    a = spill.store(['abc','defgh'])
    b = spill.store(['12345678'])
    assert_equal ['abc','defgh'], spill.load(a,[3,5])
    assert_equal ['12345678'], spill.load(b,[8])
    spill.release(a)
    assert_equal a, spill.store(['zzzzzzzz'])
    assert_equal ['zzzzzzzz'], spill.load(a,[8])
  ensure
    spill&.close
  end

  def test_target_and_draft_share_one_checkpoint_slot
    target = Struct.new(:state_bytes,:snapshot).new(8,[['abcd','efgh'],[9,8,7]])
    draft = Struct.new(:state_bytes,:snapshot).new(6,[['ij','klmn'],[7,19]])
    c = Cache.new(target, 4096, storage: :file)
    c.instance_variable_set(:@target,target)
    c.instance_variable_set(:@drafter,draft)
    c.send(:checkpoint,19)
    entry = c.instance_variable_get(:@checkpoints).fetch(19)
    assert_equal 'abcdefghijklmn',c.instance_variable_get(:@spill).instance_variable_get(:@io).pread(14,0)
    assert_equal [target.snapshot,draft.snapshot],c.send(:saved_state,entry)
  ensure
    c&.close
  end

  def test_checkpoints_round_trip_through_the_file
    target = Struct.new(:position) do
      def state_bytes = 32
      def snapshot = [[format('%032d',position)], "history #{position}"]
    end.new
    c = cache(target)
    c.instance_variable_set(:@target,target)
    [8192, 16384, 20000].each do |pos|
      target.position = pos
      c.send(:checkpoint, pos)
    end
    table = c.instance_variable_get(:@checkpoints)
    # Only the newest position survives among non-multiples of the spacing.
    assert_equal [8192, 16384, 20000], table.keys
    table.each do |pos, entry|
      assert_equal [[[format('%032d', pos)], "history #{pos}"]], c.send(:saved_state, entry)
    end
    # A newer non-multiple replaces 20000 and reuses its slot.
    slot = table[20000].first.first
    target.position = 24000
    c.send(:checkpoint, 24000)
    table = c.instance_variable_get(:@checkpoints)
    assert_equal [8192, 16384, 24000], table.keys
    assert_equal slot, table[24000].first.first
    assert_equal [format('%032d', 24000)], c.send(:saved_state, table[24000]).first.first
    # Rewinding to the start finds no checkpoint and resets the target.
    assert_equal [], c.send(:saved_state, table[0])
  ensure
    c&.close
  end

  # Checkpoints thin out with distance from the tail. The kept set stays valid
  # as the tail advances, so a dropped position is never needed again, and a
  # rewind of d tokens re-prefills at most max(SPACING, GROWTH*d) tokens.
  def test_checkpoints_thin_out_geometrically_from_the_tail
    spacing = Citri::PromptCache::SPACING
    growth = Citri::PromptCache::GROWTH
    thin = Citri::PromptCache.method(:thin_checkpoints)
    {32 => 12, 128 => 16}.each do |blocks,limit|
      set = []
      tails = (1..blocks).flat_map { |i| [i*spacing-1234, i*spacing] }
      tails.each do |tail|
        kept = thin.(set,tail)
        assert_empty kept - set
        set = kept << tail
        # Every later tail accepts the current set without changes.
        assert_equal set - [tail], thin.(set - [tail],tail) if tail == tails.last
      end
      tail = tails.last
      assert_operator set.size, :<=, limit
      (spacing...tail).step(997) do |r|
        nearest = ([0] + set.select { |n| n <= r }).max
        assert_operator r-nearest, :<=, [spacing, growth*(tail-r)].max
      end
    end
  end

  def test_append_keeps_the_normal_end_of_prompt_checkpoint
    each_storage do |storage|
      c = cache(storage: storage)
      ids = Array.new(64_668, 1)
      assert_equal 0, warm(c, 'same', ids)
      assert_equal ids.length - 1, warm(c, 'same', ids + Array.new(83, 2))
      c
    end
  end

  def test_question_edge_survives_successive_edits
    each_storage do |storage|
      c = cache(storage: storage)
      [20_748, 64_668].each do |n|
        prefix = Array.new(n - 16, n)
        4.times do |i|
          ids = prefix + Array.new(16, i)
          expected = i.zero? ? 0 : ((n - 1 - 128) / 512) * 512
          assert_equal expected, warm(c, 'same', ids)
        end
      end
      c
    end
  end

  def test_short_prompt_and_early_edit
    each_storage do |storage|
      c = cache(storage: storage)
      ids = Array.new(12_002, 1)
      warm(c, 'same', ids)
      ids[-20] = 2
      assert_equal 8192, warm(c, 'same', ids)
      long = Array.new(20_748, 1)
      warm(c, 'same', long)
      long[100] = 2
      assert_equal 0, warm(c, 'same', long)
      assert_equal 0, warm(c, 'same', long, reuse: false)
      c
    end
  end

  # A target whose K/V files may be named and hold more after the K/V, as a
  # saved session does; the engines read their K/V from offset 0.
  class SessionTarget < Target
    def transfer_kv(n,kv,stored_tokens=nil)
      return super if kv.is_a?(Array) || !stored_tokens
      @rows = kv.pread(kv_bytes(n),0).unpack('Q*')
    end
  end

  class SessionCache < Cache
    attr_accessor :fingerprint
  end

  def test_a_saved_session_restores_in_another_cache
    Dir.mktmpdir do |dir|
      each_storage do |storage|
        ids = (1..20_000).to_a
        a = SessionCache.new(SessionTarget.new, storage: storage)
        a.fingerprint = 'model 1'
        warm(a, 'chat', ids)
        path = File.join(dir, "chat-#{storage}")
        tokens, bytes = a.save_session(path)
        assert_equal ids.size - 1, tokens
        assert_equal bytes, File.size(path)
        a.close
        b = SessionCache.new(SessionTarget.new, storage: storage)
        b.fingerprint = 'model 1'
        warm(b, 'other', [7, 8, 9])
        assert_equal [ids.size - 1, bytes], b.restore_session(path)
        # The live session continues where it was saved, and its checkpoints
        # still serve a rewind; the replaced session was parked.
        assert_equal ids.size - 1, warm(b, 'chat', ids + [5])
        assert_equal 8192, warm(b, 'chat', ids.first(9000) + [1, 2, 3])
        assert_equal 2, warm(b, 'other', [7, 8, 9])
        b
      end
    end
  end

  def test_restoring_a_session_checks_the_engine
    Dir.mktmpdir do |dir|
      a = SessionCache.new(SessionTarget.new, storage: :ram)
      a.fingerprint = 'model 1'
      warm(a, nil, [1, 2, 3])
      path = File.join(dir, 's')
      a.save_session(path)
      b = SessionCache.new(SessionTarget.new, storage: :ram)
      b.fingerprint = 'model 2'
      warm(b, nil, [4, 5])
      assert_raises(ArgumentError) { b.restore_session(path) }
      assert_equal [4, 5].first(1), b.instance_variable_get(:@target).tokens
      File.write(path, 'not a session')
      b.fingerprint = 'model 1'
      assert_raises(ArgumentError) { b.restore_session(path) }
      plain = cache(SessionTarget.new, storage: :ram)
      warm(plain, nil, [1, 2])
      assert_raises(ArgumentError) { plain.save_session(path) }
    end
  end

  def test_session_metadata_round_trips_as_tagged_json
    value = [nil, :reset, [1, 2.5, 'bytes'.b], {'k' => [true, false]}, -3]
    assert_equal value, Citri::SessionFile.decode(JSON.parse(JSON.generate(Citri::SessionFile.encode(value))))
    assert_raises(ArgumentError) { Citri::SessionFile.encode(Object.new) }
  end
end
