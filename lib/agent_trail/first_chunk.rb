# frozen_string_literal: true

module AgentTrail
  # Times the first chunk of a streamed reply, for the time_to_first_token_ms
  # of its LLM_RESPONSE row. RubyLLM's chat.ruby_llm event has no such time,
  # so the subscriber starts a clock in fiber storage when the event starts,
  # the streaming block that AgentTrail.stream wraps stops it at the first
  # chunk, and the subscriber reads it when the event ends. A chunk outside
  # a started call is ignored.
  module FirstChunk
    KEY = :agent_trail_first_chunk

    module_function

    def start
      Fiber[KEY] = [now, nil]
    end

    def mark
      clock = Fiber[KEY]
      clock[1] ||= now if clock
    rescue
      nil # timing must never break the app's stream
    end

    # Milliseconds from start to the first chunk, or nil; the clock is
    # cleared either way.
    def take
      started, first = Fiber[KEY]
      Fiber[KEY] = nil if started
      ((first - started) * 1000).round if first
    end

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
