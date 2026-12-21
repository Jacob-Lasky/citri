require 'tmpdir'
require_relative 'cancelled'

module Citri
  # File-backed checkpoints spill to a file in TMPDIR that is unlinked as soon as
  # it is opened: they cost disk space instead of memory, and the space is
  # freed whenever the process exits. The page cache keeps recent ones warm.
  class SpillFile
    def self.open
      path = File.join(Dir.tmpdir,"citri-#{Process.pid}-#{Random.rand(1<<32).to_s(16)}")
      io = File.open(path,File::RDWR|File::CREAT|File::EXCL,0600)
      File.unlink(path)
      io
    rescue SystemCallError
      io&.close
      raise
    end

    def initialize(slot_bytes)
      @io = self.class.open
      @slot, @free, @refs = slot_bytes, [], []
    end

    # Save each state range directly, without joining a whole checkpoint in RAM.
    def store(parts)
      raise ArgumentError, 'checkpoint larger than its slot' if parts.sum(&:bytesize) > @slot
      index = @free.last || @refs.size
      pos = index*@slot
      parts.each do |data|
        raise IOError, 'short checkpoint write' unless @io.pwrite(data,pos) == data.bytesize
        pos += data.bytesize
      end
      @free.pop
      @refs[index] = 1
      index
    end

    def load(index,sizes)
      pos = index*@slot
      sizes.map do |bytes|
        data = @io.pread(bytes,pos)
        raise IOError, 'short checkpoint read' unless data.bytesize == bytes
        pos += bytes
        data
      end
    end

    # An unkeyed fork may still use a checkpoint held by the parked branch.
    def retain(index) = @refs[index] += 1
    def release(index)
      @refs[index] -= 1
      @free << index if @refs[index].zero?
    end
    def close = @io.close
  end

  # One resident sequence with checkpoints, and parked sessions in host memory
  # or a spill file. The token history describes the KV actually written on
  # device, including any accepted draft tokens. Checkpoints only belong to
  # this history.
  #
  # An engine subclasses it. bind(sampling, prompt_tokens) builds the graphs
  # for a request and sets @target, and @drafter if there is one; it can
  # call park(@session_limit) and release_graph first. prefill_segment(ids,
  # pos, stop, timings) prefills ids[pos...stop], and decode(ids, boundary,
  # limit, sampling, seed, timings) steps the last prompt token and yields
  # each output token. release_device frees what bind made, prepare_sampling
  # adapts a request's sampling to its prompt, and begin_prompt runs before
  # the first prefill.
  #
  # The target provides position, tokens, kv_bytes(n), transfer_kv(n, kv,
  # stored_tokens = nil), state_bytes, snapshot and rewind(position, state);
  # a drafter provides state_bytes, snapshot and rewind(state). A snapshot
  # is [parts, meta]: byte strings the cache may store in a file, and
  # whatever the engine needs to restore them. A nil state resets.
  class PromptCache
    Cancelled = Citri::Cancelled
    SPACING = Integer(ENV.fetch('CITRI_CACHE_SPACING','8192'))
    Parked = Struct.new(:key, :tokens, :kv, :state, :checkpoints, :bytes)
    attr_reader :cached_tokens

    def initialize(capacity, sessions: 4, ram_mib: 1024, storage: :ram)
      raise ArgumentError, 'cache-sessions must be positive' unless sessions.positive?
      raise ArgumentError, 'cache-storage must be file or ram' unless [:file,:ram].include?(storage)
      @file_backed = storage == :file
      @session_limit, @budget = sessions, ram_mib*1024**2
      @parked = []
      @checkpoints = {}
      @capacity = capacity
    end

    def close
      trim_parked(0,0)
      release_graph
      @spill&.close
    end

    def generate(ids, limit, sampling:, seed:, reuse:, key: nil, timings: nil, &emit)
      sampling = prepare_sampling(sampling, ids)
      bind(sampling,ids.size-1)
      boundary = ids.size - 1
      position = select_session(key,ids,boundary,reuse)
      unless position == @target.position
        restore(position, @checkpoints[position])
        self.checkpoints = @checkpoints.reject { |n,_| n > position }
      end
      trim_parked(@session_limit-1, @checkpoints.size*state_bytes)
      @key = key
      @cached_tokens = @target.position
      fresh = ids.size - @cached_tokens - (limit.zero? ? 1 : 0)
      timings&.start_prompt(fresh, @cached_tokens)
      begin_prompt
      # Plan which checkpoint positions survive thinning at the boundary, so
      # snapshot() (a ~140 MiB state copy) only runs for those. The final
      # checkpoint table is exactly the one thinning would have left; only a
      # request cancelled mid-prefill sees a sparser table than before.
      @checkpoint_boundary = boundary
      @checkpoint_start = @target.position
      @checkpoint_plan = nil
      plan = checkpoint_plan
      snapshot_all = ENV['CITRI_CACHE_SNAPSHOT_ALL'] == '1' || ENV['CITRI_CACHE_INJECT_ALL'] == '1'
      while @target.position < boundary
        pos = @target.position
        stop = [boundary, (pos / SPACING + 1) * SPACING].min
        # A segment whose checkpoint thinning would drop needs no drafter
        # injection either: the next planned segment refills the drafter's
        # whole window (spacing >= window), or planned segments run
        # contiguously into the boundary covering it.
        # Only the boundary segment injects drafter rows: injecting at every
        # planned checkpoint cost ~550 ms per 21k prompt (128 synchronous
        # 16-row runs per segment), while the boundary segment alone refills
        # the drafter window. Intermediate checkpoints still snapshot the
        # target rings at spacing granularity; their drafter state may be
        # stale, which only lowers proposal acceptance after a branch
        # restore, never output correctness (the target verifies).
        prefill_segment(ids, pos, stop, timings, checkpoint: snapshot_all || (plan[stop] && stop == boundary))
        checkpoint(stop)
      end
      if limit.zero?
        timings&.finish_prompt
        return
      end
      decode(ids, boundary, limit, sampling, seed, timings, &emit)
    rescue Cancelled
      raise
    rescue StandardError
      # A failed dispatch may already have changed part of the device state.
      release_graph
      raise
    end

    private

    def prepare_sampling(sampling, _ids) = sampling
    def begin_prompt; end
    def release_device; end

    def release_graph
      join_pending_snapshot
      release_device
      @configuration = @target = @drafter = nil
      self.checkpoints = {}
    end

    # A checkpoint snapshot whose host copy is still running on a thread.
    class DeferredSnapshot
      def initialize(thread) = @thread = thread
      def value = @value ||= @thread.value
    end

    def join_pending_snapshot
      @pending_snapshot&.join
      @pending_snapshot = nil
    end

    # Replacing the table returns slots that no checkpoint uses any more.
    def checkpoints=(table)
      if @spill
        live = table.values.map { |slot,_| slot.first }
        @checkpoints.each_value { |slot,_| @spill.release(slot.first) unless live.include?(slot.first) }
      end
      @checkpoints = table
    end

    def states = [@target, @drafter].compact

    # The snapshots of the target and the drafter. In a file they share one
    # slot; the metadata and the range lengths stay in memory. With defer:
    # (RAM storage only), the device-to-staging copies run now and a thread
    # copies staging into Ruby strings while the next segment computes on
    # the GPU; the next snapshot joins that thread before it overwrites
    # staging, and saved_state resolves the deferred value on use.
    def snapshot(defer: false)
      join_pending_snapshot
      if defer && !@file_backed && ENV['CITRI_CACHE_DEFER_SNAPSHOT'] != '0' &&
         states.all? { |s| s.respond_to?(:begin_snapshot) }
        finishers = states.map(&:begin_snapshot)
        thread = Thread.new { finishers.map(&:call) }
        thread.report_on_exception = false
        @pending_snapshot = thread
        return [nil, DeferredSnapshot.new(thread)]
      end
      snapshots = states.map(&:snapshot)
      return [nil, snapshots] unless @file_backed
      parts = snapshots.flat_map(&:first)
      @spill ||= SpillFile.new(state_bytes)
      [[@spill.store(parts), parts.map(&:bytesize)], snapshots.map { |part, meta| [part.size, meta] }]
    end

    # Position 0 has no checkpoint: nil states reset the target and drafter.
    def saved_state(entry)
      return [] unless entry
      slot, snapshots = entry
      snapshots = snapshots.value if snapshots.is_a?(DeferredSnapshot)
      return snapshots unless slot
      parts = @spill.load(*slot)
      snapshots.map { |count, meta| [parts.shift(count), meta] }
    end

    def restore(position, entry)
      target, draft = saved_state(entry)
      @target.rewind(position,target)
      @drafter&.rewind(draft)
    end

    def reusable(tokens, checkpoints, ids, boundary)
      n = 0
      max = [tokens.size,boundary].min
      n += 1 while n < max && ids[n] == tokens[n]
      return n if n == tokens.size
      checkpoints.keys.select { |pos| pos <= n }.max || 0
    end

    def select_session(key, ids, boundary, reuse)
      live = @target.tokens
      active = reuse && key == @key ? reusable(live,@checkpoints,ids,boundary) : 0
      best = nil
      position = active
      if reuse
        @parked.each do |entry|
          next unless entry.key == key
          n = reusable(entry.tokens,entry.checkpoints,ids,boundary)
          next if key.nil? && n*4 < entry.tokens.size
          best, position = entry, n if n > position
        end
      end
      if best
        @parked.delete_if { |entry| entry.equal?(best) }
        resume(best,position)
      elsif !live.empty? && (key != @key || (reuse && !key && active*2 < live.size))
        park
      end
      if !best && key != @key
        # Different explicit identities have independent rollback histories.
        self.checkpoints = {}
      end
      position
    end

    def resume(entry,position)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      # A partial resume (a shorter or divergent branch sharing a prefix)
      # must not destroy the parked tail: keep the original entry parked so
      # returning to the full history still hits the cache instead of
      # re-prefilling tens of thousands of tokens.
      fork = position < entry.tokens.size
      park unless entry.key && entry.key == @key
      @target.transfer_kv(position,entry.kv,entry.tokens.size)
      @target.tokens.replace(entry.tokens.first(position))
      restore(position, position == entry.tokens.size ? entry.state : entry.checkpoints.fetch(position))
      self.checkpoints = {}
      @checkpoints = entry.checkpoints.select { |n,_| n <= position }
      @checkpoints.each_value { |slot,_| @spill.retain(slot.first) } if @file_backed
      warn format('citri cache-resume: restored %d/%d tokens, %.0f MiB parked, %.2fs', position, entry.tokens.size,
                  entry.bytes/1048576.0, Process.clock_gettime(Process::CLOCK_MONOTONIC)-started)
      @parked << entry if fork
      fork_kept = fork
    ensure
      discard(entry) unless fork_kept
    end

    def state_bytes = states.sum(&:state_bytes)
    def parked_bytes = @parked.sum(&:bytes)

    def discard(entry)
      return unless @file_backed
      entry.kv.close
      @spill.release(entry.state.first.first)
      entry.checkpoints.each_value { |slot,_| @spill.release(slot.first) }
    end

    def trim_parked(count, reserved_bytes)
      discard(@parked.shift) while !@parked.empty? && (@parked.size > count || parked_bytes+reserved_bytes > @budget)
    end

    def park(max_entries = @session_limit-1)
      tokens = @target.tokens
      return if tokens.empty? || max_entries.zero?
      bytes = @target.kv_bytes(tokens.size) + state_bytes + tokens.size*8
      return if bytes > @budget
      if @key && (old = @parked.find { |entry| entry.key == @key })
        # Replace the parked entry only when the live sequence extends it.
        # A shorter divergent branch keeps the longer parked fork alive.
        if tokens.size >= old.tokens.size && tokens.first(old.tokens.size) == old.tokens
          @parked.delete(old)
          discard(old)
        end
      end
      points = @checkpoints.dup
      # A prefill-only request already saved the live end of the sequence.
      tip = points.delete(tokens.size)
      points.shift until points.empty? || bytes + points.size*state_bytes <= @budget
      bytes += points.size*state_bytes
      trim_parked(max_entries-1, bytes)
      kv = @file_backed ? SpillFile.open : []
      begin
        @target.transfer_kv(tokens.size,kv)
        if tip
          state = tip
          @spill&.retain(state.first.first)
          points[tokens.size] = tip
        else
          state = snapshot
        end
        points.each_value { |slot,_| @spill.retain(slot.first) } if @file_backed
      rescue StandardError
        kv.close if @file_backed
        raise
      end
      @parked << Parked.new(@key,tokens.dup,kv,state,points,bytes)
      warn format('citri cache-park: %d tokens, %.0f MiB (kv %.0f MiB, state %.0f MiB, %d checkpoints), %d parked',
                  tokens.size, bytes/1048576.0, @target.kv_bytes(tokens.size)/1048576.0,
                  state_bytes/1048576.0, points.size, @parked.size)
    end

    # The gap between neighboring checkpoints may grow with their distance from
    # the tail: at most max(SPACING, GROWTH*(tail-newer)), with position 0 as an
    # implicit checkpoint. Allowances only grow as the tail advances, so a
    # dropped position is never needed again, and rewinding d tokens re-prefills
    # at most max(SPACING, GROWTH*d) tokens.
    GROWTH = 0.5
    def self.thin_checkpoints(positions, tail)
      kept = [tail]
      older = positions.select { |n| n < tail }.sort.reverse
      older.each_with_index do |n,i|
        kept << n if kept.last - (older[i+1] || 0) > [SPACING, GROWTH*(tail-kept.last)].max
      end
      kept.drop(1)
    end

    # Positions whose snapshot thinning at @checkpoint_boundary would keep,
    # simulating the same thinning over every remaining segment stop.
    def checkpoint_plan
      return @checkpoint_plan if @checkpoint_plan
      kept = @checkpoints.keys
      pos = @checkpoint_start
      while pos < @checkpoint_boundary
        stop = [@checkpoint_boundary, (pos / SPACING + 1) * SPACING].min
        survivors = PromptCache.thin_checkpoints(kept, stop)
        kept = kept.select { |n| survivors.include?(n) } + [stop]
        pos = stop
      end
      @checkpoint_plan = kept.to_h { |n| [n, true] }
    end

    def checkpoint(position)
      survivors = PromptCache.thin_checkpoints(@checkpoints.keys,position)
      kept = @checkpoints.select { |n,_| survivors.include?(n) }
      if @checkpoint_boundary && ENV['CITRI_CACHE_SNAPSHOT_ALL'] != '1' &&
         !checkpoint_plan[position]
        self.checkpoints = kept
        return
      end
      bytes = state_bytes
      if bytes > @budget
        self.checkpoints = kept
        return
      end
      kept.shift while !kept.empty? && (kept.size+1)*bytes + parked_bytes > @budget
      self.checkpoints = kept
      trim_parked(@session_limit-1, (@checkpoints.size+1)*bytes)
      @checkpoints[position] = snapshot(defer: true)
    end
  end
end
