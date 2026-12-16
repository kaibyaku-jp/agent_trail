# frozen_string_literal: true

module AgentTrail
  # Keeps or drops whole conversations by config.sample_rate. Inside
  # with_context the choice follows the trace_id, so every call of a trace
  # gets the same answer, whichever adapter recorded it. A call outside any
  # block is a trace of its own and is drawn at random. It reads the trace
  # ID's last 8 hex digits: an ID taken from an OpenTelemetry span may begin
  # with a timestamp, as AWS X-Ray's do, but ends in random digits.
  module Sampling
    module_function

    def sampled?(config, run, random = Random)
      rate = config.sample_rate
      return true if rate >= 1
      return false if rate <= 0
      return random.rand < rate unless run

      trace_sampled?(config, run.trace_id)
    end

    def trace_sampled?(config, trace_id)
      rate = config.sample_rate
      return true if rate >= 1
      return false if rate <= 0

      trace_id[-8, 8].to_i(16) < (rate * 0x1_0000_0000)
    end
  end
end
