require 'tmpdir'
require_relative 'cancelled'
require_relative 'session_file'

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
  # pos, stop, timings) prefills ids[pos...stop]; the prompt's last segment
  # ends at ids.size-1, and an engine may leave a drafter's features out of
  # the others, since only that segment's drafter state has to be current
  # (a restored intermediate checkpoint then proposes less until the
  # drafter's window refills, but the target still verifies every token).
  # decode(ids, boundary, limit, sampling, seed, timings) steps the last
  # prompt token and yields each output token. release_device frees what
  # bind made, prepare_sampling adapts a request's sampling to its prompt,
  # and begin_prompt runs before the first prefill. Work that is neither
  # prefill nor decode (moving weights in or out of GPU memory) runs in
  # timings.excluded { ... } when timings is given.
  #
  # The target provides position, tokens, kv_bytes(n), transfer_kv(n, kv,
  # stored_tokens = nil), state_bytes, snapshot and rewind(position, state);
  # a drafter provides state_bytes, snapshot and rewind(state). A snapshot
  # is [parts, meta]: byte strings the cache may store in a file, and
  # whatever the engine needs to restore them. A nil state resets.
  #
  # Optionally, both provide begin_snapshot, which copies the state to host
  # staging and returns a callable that builds the same [parts, meta] from
  # it. When both have it and storage is in RAM, the checkpoints taken while
  # prefilling use it: the cache runs the callable on a thread while the
  # engine prefills the next segment or decodes, so neither may write that
  # staging, and joins the thread before the next snapshot, restore, park,
  # resume or release. Otherwise, and for parking, the cache calls snapshot.
  class PromptCache
    Cancelled = Citri::Cancelled
    SPACING = 8192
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

    # Writes the live session (its K/V, state and checkpoints) to path, for
    # restore_session, possibly in another process. Needs a fingerprint
    # from the engine: what the saved state depends on, such as the model
    # files and the options that change its layout. Returns the tokens and
    # bytes written.
    def save_session(path)
      raise ArgumentError, 'this engine cannot save sessions' unless respond_to?(:fingerprint)
      join_pending_snapshot
      tokens = @target&.tokens
      raise ArgumentError, 'there is no session to save' if tokens.nil? || tokens.empty?
      live = states.map(&:snapshot)
      points = @checkpoints.sort.map { |position, entry| [position, saved_state(entry)] }
      bytes = SessionFile.write(path, fingerprint: fingerprint, key: @key, tokens: tokens, live: live, checkpoints: points,
                                kv: ->(io) { @target.transfer_kv(tokens.size, io) })
      [tokens.size, bytes]
    end

    # Makes the session saved at path the live one, parking the live
    # session first as a switch between conversations does. Returns the
    # tokens and bytes read.
    def restore_session(path)
      raise ArgumentError, 'this engine cannot save sessions' unless respond_to?(:fingerprint)
      join_pending_snapshot
      raise ArgumentError, 'the engine has no device state yet' unless @target
      File.open(path, 'rb') do |io|
        saved = SessionFile.read(io)
        raise ArgumentError, 'the session was saved for another model or setup' unless saved['fingerprint'] == fingerprint
        tokens = saved.fetch('tokens')
        raise ArgumentError, "the session's #{tokens.size} tokens exceed the context" if tokens.size > @capacity
        raise ArgumentError, 'the session K/V does not match this model' unless saved['kv_bytes'] == @target.kv_bytes(tokens.size)
        park
        self.checkpoints = {}
        @target.transfer_kv(tokens.size, io, tokens.size)
        @target.tokens.replace(tokens)
        restore(tokens.size, [nil, saved['live']])
        # The table as it was saved, which thinning already shaped; the oldest
        # go first if this cache's budget is smaller.
        points = saved['checkpoints']
        points.shift until points.empty? || points.size*state_bytes <= @budget
        @checkpoints = points.to_h { |position, snapshots| [position, stored_checkpoint(snapshots)] }
        @key = saved['key']
        [tokens.size, io.size]
      end
    end

    def close
      trim_parked(0,0)
      release_graph
      @spill&.close
    end

    def generate(ids, limit, sampling:, seed:, reuse:, key: nil, timings: nil, &emit)
      # Restoring, parking and resuming reuse the state staging that a
      # deferred snapshot may still be reading.
      join_pending_snapshot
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
      # A changed final question can otherwise miss up to SPACING tokens.
      # Split only at an existing 512-token batch boundary, or
      # reuse a matching checkpoint left by an earlier suffix edit.
      @question_edge = nil
      if reuse && boundary >= 16_384
        edge = ((boundary - 128) / 512) * 512
        previous = [@checkpoint_start, ((boundary - 1) / SPACING) * SPACING].max
        @question_edge = edge if edge >= previous && (edge - previous) % 512 == 0
      end
      @checkpoint_plan = nil
      while @target.position < boundary
        pos = @target.position
        stop = next_stop(pos)
        prefill_segment(ids, pos, stop, timings)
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
    # slot; the metadata and the range lengths stay in memory. With defer:,
    # RAM storage and begin_snapshot on both, the copies to staging run now
    # and a thread builds the snapshots while the GPU continues (see the
    # class comment for when it is joined); saved_state resolves the
    # deferred value on use.
    def snapshot(defer: false)
      join_pending_snapshot
      if defer && !@file_backed &&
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

    # A checkpoint table entry for snapshots ([parts, meta] each), in RAM or
    # in the spill file, as snapshot stores them.
    def stored_checkpoint(snapshots)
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
      join_pending_snapshot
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

    # Keep the planning pass and the actual prefill on the same schedule.
    def next_stop(pos)
      stop = [@checkpoint_boundary, (pos / SPACING + 1) * SPACING].min
      @question_edge && pos < @question_edge ? [stop, @question_edge].min : stop
    end

    # Positions whose snapshot thinning at @checkpoint_boundary would keep,
    # simulating the same thinning over every remaining segment stop.
    def checkpoint_plan
      return @checkpoint_plan if @checkpoint_plan
      kept = @checkpoints.keys
      pos = @checkpoint_start
      while pos < @checkpoint_boundary
        stop = next_stop(pos)
        survivors = PromptCache.thin_checkpoints(kept, stop)
        kept = kept.select { |n| survivors.include?(n) } + [stop]
        pos = stop
      end
      kept << @question_edge if @question_edge
      @checkpoint_plan = kept.to_h { |n| [n, true] }
    end

    def checkpoint(position)
      survivors = PromptCache.thin_checkpoints(@checkpoints.keys,position)
      survivors << @question_edge if @question_edge && position == @checkpoint_boundary
      kept = @checkpoints.select { |n,_| survivors.include?(n) }
      if @checkpoint_boundary && !checkpoint_plan[position]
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
