# frozen_string_literal: true

module AgentTrail
  # Carries the with_context values and the trace into ActiveJob jobs, so the
  # LLM calls a job makes are recorded as part of the conversation that
  # enqueued it. In Rails the Railtie includes it in every job; elsewhere,
  # include it in your base job class:
  #
  #   class ApplicationJob < ActiveJob::Base
  #     include AgentTrail::JobContext
  #   end
  #
  # The context goes into the job's serialized data under "agent_trail", as
  # strings, and is restored around perform. A job enqueued outside any
  # with_context block carries nothing. A retried job keeps the context it
  # was first enqueued with.
  module JobContext
    KEY = "agent_trail"

    def self.included(base)
      # Rails includes it in ActiveJob::Base; an app that also includes it in
      # ApplicationJob must not restore the context twice.
      return if base.superclass.include?(self)

      base.around_perform do |job, block|
        Context.restore(job.agent_trail_context) { block.call }
      end
    end

    def agent_trail_context
      @agent_trail_context ||= Context.dump
    end

    def serialize
      payload = agent_trail_context
      payload ? super.merge(KEY => payload) : super
    end

    def deserialize(job_data)
      super
      @agent_trail_context = job_data[KEY]
    end
  end
end
