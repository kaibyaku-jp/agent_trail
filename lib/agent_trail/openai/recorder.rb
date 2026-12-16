# frozen_string_literal: true

require "json"
require "logger"

module AgentTrail
  module OpenAI
    # Records the openai gem's chat completions and Responses API calls,
    # from the request OpenAI::Client#request is given and what it returns:
    # LLM_REQUEST and LLM_RESPONSE, or LLM_ERROR. The gem has no tracing of
    # its own, so AgentTrail::OpenAI puts this in front of that method. Its
    # chat tool runner is recorded as an agent, AGENT_STARTING and
    # AGENT_COMPLETED (or AGENT_ERROR), with the calls it makes and the
    # tools it runs, TOOL_STARTING and TOOL_COMPLETED (or TOOL_ERROR), under
    # its span.
    #
    # Who and what a call belongs to is taken when the request starts: a
    # stream is often read after the with_context block that made it has
    # ended, or inside another user's block. A stream is recorded when it
    # ends: read to the end, left early or failed, or, from stream_raw,
    # closed. The text of a reply is read only with capture_content.
    #
    # Nothing here may break the app or change what the gem returns: a
    # failure is logged and the call is dropped.
    class Recorder
      PATHS = %w[chat/completions responses].freeze

      # Taken when a request starts. root is the outermost with_context
      # block, to be told it recorded a call.
      Start = Data.define(:trace_id, :span_id, :parent_span_id, :invocation_id, :context, :root, :sampled)

      # sink: what takes the rows; nil, the default, is the writer that
      # AgentTrail.start started. config: nil, the default, is
      # AgentTrail.config.
      def initialize(sink: nil, config: nil, logger: nil)
        @sink = sink
        @config = config
        @logger = logger
        @warned = {}
      end

      attr_writer :logger

      # Sends req on by yielding it, maybe with an on_call_finished option
      # added, and returns what the gem returns.
      def request(client, req)
        call = begin
          start_call(client, req)
        rescue => e
          warn_dropped(e)
          nil
        end
        return yield(req) unless call

        returned = false
        begin
          result = yield(call.req)
          returned = true
        rescue Exception => e # standard:disable Lint/RescueException
          # Any exception, so a call stopped by Timeout or Interrupt is
          # recorded as an error; it is raised again unchanged.
          finish(call, error: e)
          raise
        ensure
          # Left by throw, which raises nothing.
          finish(call, error: CANCELLED) unless returned
        end
        watch(call, result)
        result
      end

      CANCELLED = ErrorType.new(name: "cancelled")
      private_constant :CANCELLED

      # Runs the tool runner's loop, given its params, as an agent: the
      # calls and tool runs in it are children of the agent's span. Outside
      # with_context the agent is a trace of its own.
      def agent(params)
        agent = begin
          start_agent(params)
        rescue => e
          warn_dropped(e)
          nil
        end
        return yield unless agent

        returned = false
        begin
          result = yield
          returned = true
          result
        rescue Exception => e # standard:disable Lint/RescueException
          agent.error = e
          raise
        ensure
          agent.error ||= CANCELLED unless returned
          finish_agent(agent)
        end
      end

      # The runner's prepared tool call, handler and arguments, with the
      # handler wrapped so its run is recorded. Anything shaped otherwise is
      # left as it is.
      def with_tool_recorded(prepared)
        return prepared unless prepared.is_a?(Array) && prepared.length == 3 && prepared[1].respond_to?(:call)

        wire_call, handler, arguments = prepared
        name = dig(wire_call, :function, :name).to_s
        [wire_call, ->(args) { tool(name, args) { handler.call(args) } }, arguments]
      rescue => e
        warn_dropped(e)
        prepared
      end

      # A tool run: TOOL_STARTING and TOOL_COMPLETED, or TOOL_ERROR when the
      # handler raised. What it returns is kept only with capture_content.
      def tool(name, arguments)
        start = begin
          start_tool
        rescue => e
          warn_dropped(e)
          nil
        end
        return yield unless start

        tool = ToolCall.new(name: name, origin: "LOCAL", started_at: Time.now, **ids(start))
        tool.args = arguments if config.capture_content
        returned = false
        begin
          output = yield
          returned = true
          tool.result = output if config.capture_content
          output
        rescue Exception => e # standard:disable Lint/RescueException
          tool.error = e
          raise
        ensure
          tool.error ||= CANCELLED unless returned
          finish_tool(tool, start)
        end
      end

      # A running tool runner. span is the agent's span in Context.
      AgentStart = Struct.new(:span, :token, :model, :instruction, :error)
      private_constant :AgentStart

      # The state of one call, from its request to its end.
      class Call
        attr_reader :start, :body, :api, :started_at, :started_mono
        attr_accessor :req, :retries, :first_mono, :model, :finish_reason, :usage, :text, :tool_calls, :error,
          :response, :request_id, :sent

        def initialize(start, req, api)
          @start = start
          @req = req
          @body = req[:body]
          @api = api
          @started_at = Time.now
          @started_mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          @text = +""
          @tool_calls = {}
          @mutex = Mutex.new
        end

        # True the first time only, so a call is recorded once.
        def finish!
          @mutex.synchronize { !@finished && (@finished = true) }
        end

        # Lets go of the request and the reply once recorded: the app may
        # keep a stream long after, and the prompt may hold large images.
        def release!
          @req = @body = @response = @usage = @text = @tool_calls = nil
        end
      end

      private

      def start_agent(params)
        return unless recording?

        model = get(params, :model)&.to_s
        instruction = if config.capture_content
          system = Array(get(params, :messages)).select { |m| SYSTEM_ROLES.include?(get(m, :role).to_s) }
          system.filter_map { |m| message_text(m) }.join("\n\n") unless system.empty?
        end
        token = Object.new
        AgentStart.new(span: Context.start_agent(nil, token), token: token, model: model, instruction: instruction)
      end

      # Closes the agent's span even when recording it fails, so it cannot
      # outlive the run.
      def finish_agent(agent)
        span = Context.finish_agent(agent.token)
        return unless span && recording? && Sampling.trace_sampled?(config, span.run.trace_id)

        run = AgentRun.new(
          model: agent.model, instruction: agent.instruction, started_at: span.started_at, finished_at: Time.now,
          error: agent.error, trace_id: span.run.trace_id, span_id: span.span_id,
          parent_span_id: span.parent_span_id, invocation_id: span.run.invocation_id
        )
        (@sink || AgentTrail.writer).call(RowBuilder.new(config: config, context: AgentTrail.current_context).agent_rows(run))
        Context.record!
      rescue => e
        warn_dropped(e)
      end

      def start_tool
        return unless recording?

        start = start_now
        return unless start.sampled

        start.root&.record!
        start
      end

      def finish_tool(tool, start)
        tool.finished_at = Time.now
        tool.result = nil if tool.error
        (@sink || AgentTrail.writer)&.call(RowBuilder.new(config: config, context: start.context).tool_rows(tool))
      rescue => e
        warn_dropped(e)
      end

      # Who and what something starting now belongs to.
      def start_now
        run = Context.current_run
        trace_id = run&.trace_id || Ids.trace_id
        Start.new(
          trace_id: trace_id, span_id: Ids.span_id, parent_span_id: run && Context.parent_span_id(run),
          invocation_id: run&.invocation_id, context: AgentTrail.current_context, root: Context.current_root,
          sampled: Sampling.trace_sampled?(config, trace_id)
        )
      end

      def ids(start)
        {trace_id: start.trace_id, span_id: start.span_id, parent_span_id: start.parent_span_id,
         invocation_id: start.invocation_id}
      end

      def start_call(client, req)
        return unless req.is_a?(Hash) && req[:method] == :post && PATHS.include?(req[:path]) && recording?

        start = start_now
        return unless start.sampled

        # The block learns now that it has a call, so it writes its
        # INVOCATION_* rows even if a stream ends after it.
        start.root&.record!
        call = Call.new(start, req, (req[:path] == "responses") ? :responses : :chat)
        call.req = with_retry_count(client, req, call)
        call
      end

      # The gem reports the retries it made to on_call_finished; ours passes
      # the report on to the app's own, given to the call or the client. A
      # value the gem would reject is left for the gem to reject.
      def with_retry_count(client, req, call)
        options = req[:options]
        return req unless options.nil? || options.is_a?(Hash)

        theirs = (options || {}).fetch(:on_call_finished) do
          client.on_call_finished if client.respond_to?(:on_call_finished)
        end
        return req unless theirs.nil? || theirs.respond_to?(:call)

        req.merge(options: (options || {}).merge(on_call_finished: call_finished(call, theirs)))
      end

      # Made apart from the request, so the gem keeping the callback does
      # not keep the request body.
      def call_finished(call, theirs)
        lambda do |event|
          call.sent = true
          call.retries = event.retries_sent if event.respond_to?(:retries_sent)
          call.request_id ||= event.request_id if event.respond_to?(:request_id)
          theirs&.call(event)
        end
      end

      def watch(call, result)
        if defined?(::OpenAI::Internal::Type::BaseStream) && result.is_a?(::OpenAI::Internal::Type::BaseStream)
          watch_stream(call, result)
        else
          finish(call, response: response_of(result))
        end
      rescue => e
        warn_dropped(e)
      end

      # The tool runner asks for the raw JSON, as a StringIO, and parses it
      # itself; it is read here too, without moving the app's position. A
      # reply that does not parse is recorded without its content, and the
      # tool runner raises its own error for it.
      def response_of(result)
        return result unless result.is_a?(StringIO)

        JSON.parse(result.string, symbolize_names: true)
      rescue JSON::ParserError
        nil
      end

      # Wraps the stream's events as the gem itself does to log them: each
      # event is seen on its way to the app, and the call is recorded when
      # the stream ends. An error the app's own block raises is not the
      # call's.
      def watch_stream(call, stream)
        call.request_id ||= stream._request_id if stream.respond_to?(:_request_id)
        source = stream.instance_variable_get(:@iterator)
        util = ::OpenAI::Internal::Util
        return finish(call) unless source.respond_to?(:each) && util.respond_to?(:fused_enum)

        events = Enumerator.new do |yielder|
          in_app = false
          source.each do |event|
            see(call, event)
            in_app = true
            yielder << event
            in_app = false
          end
        rescue Exception => e # standard:disable Lint/RescueException
          call.error ||= e unless in_app
          raise
        end
        wrapped = util.fused_enum(events) do
          util.close_fused!(source)
        ensure
          finish(call)
        end
        stream.instance_variable_set(:@iterator, wrapped)
      end

      def see(call, event)
        call.first_mono ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) if output?(call, event)
        (call.api == :responses) ? see_response_event(call, event) : see_chunk(call, event)
      rescue => e
        warn_dropped(e)
      end

      def output?(call, event)
        if call.api == :responses
          get(event, :type).to_s.end_with?(".delta")
        else
          # The first chunk often holds only the role and an empty content.
          delta = get(first_choice(event), :delta)
          [get(delta, :content), get(delta, :refusal)].any? { |text| text.is_a?(String) && !text.empty? } ||
            !Array(get(delta, :tool_calls)).empty?
        end
      end

      # The first choice; with n above 1 each chunk holds one choice, of any
      # index, and only the first choice is recorded.
      def first_choice(response)
        Array(get(response, :choices)).find { |choice| (get(choice, :index) || 0) == 0 }
      end

      def see_response_event(call, event)
        case get(event, :type).to_s
        when "response.completed", "response.incomplete", "response.failed"
          call.response = get(event, :response)
        when "error"
          call.error ||= ErrorType.new(name: (get(event, :code) || "error").to_s, message: get(event, :message))
        end
      end

      def see_chunk(call, chunk)
        call.model ||= get(chunk, :model)
        call.usage = get(chunk, :usage) || call.usage
        choice = first_choice(chunk)
        return unless choice

        call.finish_reason = get(choice, :finish_reason) || call.finish_reason
        return unless config.capture_content

        delta = get(choice, :delta)
        content = get(delta, :content)
        call.text << content if content.is_a?(String)
        Array(get(delta, :tool_calls)).each do |part|
          tool = call.tool_calls[get(part, :index) || 0] ||= {name: +"", arguments: +""}
          tool[:name] << get(get(part, :function), :name).to_s
          tool[:arguments] << get(get(part, :function), :arguments).to_s
        end
      end

      def finish(call, response: nil, error: nil)
        return unless call.finish!

        call.response = response if response
        call.error ||= error
        # The gem checks its arguments before it sends anything; a request it
        # turned down is the app's mistake, not a call.
        return if call.error.is_a?(ArgumentError) && !call.sent

        llm_call = (call.api == :responses) ? responses_call(call) : chat_call(call)
        (@sink || AgentTrail.writer)&.call(RowBuilder.new(config: config, context: call.start.context).rows_for(llm_call))
      rescue => e
        warn_dropped(e)
      ensure
        call.release! if call.respond_to?(:release!)
      end

      def base_call(call)
        start = call.start
        body = call.body
        error = call.error
        LlmCall.new(
          model: get(body, :model)&.to_s,
          started_at: call.started_at,
          finished_at: Time.now,
          time_to_first_token_ms: call.first_mono && ((call.first_mono - call.started_mono) * 1000).round,
          tools: Array(get(body, :tools)).filter_map { |t| (get(get(t, :function), :name) || get(t, :name) || get(t, :type))&.to_s },
          llm_config: {"temperature" => get(body, :temperature)}.compact,
          error: error,
          request_id: call.request_id || (error.request_id if error.respond_to?(:request_id)) ||
            (call.response._request_id if call.response.respond_to?(:_request_id)),
          retries: call.retries,
          trace_id: start.trace_id, span_id: start.span_id, parent_span_id: start.parent_span_id,
          invocation_id: start.invocation_id
        )
      end

      def chat_call(call)
        llm_call = base_call(call)
        response = call.response
        usage = get(response, :usage) || call.usage
        llm_call.model = (get(response, :model) || call.model || llm_call.model)&.to_s
        llm_call.llm_config["max_output_tokens"] = get(call.body, :max_completion_tokens) || get(call.body, :max_tokens)
        llm_call.llm_config.compact!
        add_usage(llm_call, usage, :prompt_tokens, :completion_tokens, :prompt_tokens_details, :completion_tokens_details)
        choice = first_choice(response)
        llm_call.finish_reason = (get(choice, :finish_reason) || call.finish_reason)&.to_s
        warn_once(:usage, NO_USAGE) if response.nil? && usage.nil? && call.finish_reason && llm_call.error.nil?
        return llm_call unless config.capture_content

        add_chat_prompt(llm_call, Array(get(call.body, :messages)))
        llm_call.response_text = if response
          message_text(get(choice, :message))
        else
          streamed_text(call)
        end
        llm_call
      end

      def responses_call(call)
        llm_call = base_call(call)
        response = call.response
        llm_call.model = (get(response, :model) || llm_call.model)&.to_s
        llm_call.llm_config["max_output_tokens"] = get(call.body, :max_output_tokens)
        llm_call.llm_config.compact!
        add_usage(llm_call, get(response, :usage), :input_tokens, :output_tokens, :input_tokens_details,
          :output_tokens_details)
        status = get(response, :status)&.to_s
        llm_call.finish_reason = dig(response, :incomplete_details, :reason)&.to_s || status
        if status == "failed" && llm_call.error.nil?
          failure = get(response, :error)
          llm_call.error = ErrorType.new(name: (get(failure, :code) || "failed").to_s, message: get(failure, :message))
        end
        return llm_call unless config.capture_content

        add_responses_prompt(llm_call, call.body)
        llm_call.response_text = output_text(get(response, :output)) if response
        llm_call
      end

      # The prompt counts include the cached tokens, as the ADK plugin's
      # prompt_token_count does, and the output counts the reasoning.
      def add_usage(llm_call, usage, input, output, input_details, output_details)
        return unless usage

        llm_call.input_tokens = get(usage, input)
        llm_call.output_tokens = get(usage, output)
        llm_call.cached_tokens = dig(usage, input_details, :cached_tokens)
        llm_call.thinking_tokens = dig(usage, output_details, :reasoning_tokens)
      end

      SYSTEM_ROLES = %w[system developer].freeze
      private_constant :SYSTEM_ROLES

      def add_chat_prompt(llm_call, messages)
        messages = messages.map { |m| {role: get(m, :role).to_s, content: message_text(m)} }
        if config.content_history == :full
          system, others = messages.partition { |m| SYSTEM_ROLES.include?(m[:role]) }
          llm_call.system_prompt = system.map { |m| m[:content] }.join("\n\n") unless system.empty?
        else
          last_answer = messages.rindex { |m| m[:role] == "assistant" }
          others = messages.drop(last_answer ? last_answer + 1 : 0).reject { |m| SYSTEM_ROLES.include?(m[:role]) }
        end
        llm_call.messages = others
      end

      # input is a string or a list of items: messages, and the function
      # calls and their outputs that the app sends back.
      def add_responses_prompt(llm_call, body)
        input = get(body, :input)
        items = input.is_a?(String) ? [{role: "user", content: input}] : Array(input)
        messages = items.map { |item| item_message(item) }
        instructions = get(body, :instructions)
        system, others = messages.partition { |m| SYSTEM_ROLES.include?(m[:role]) }
        if config.content_history == :full
          prompt = [(instructions if instructions.is_a?(String)), *system.map { |m| m[:content] }].compact
          llm_call.system_prompt = prompt.join("\n\n") unless prompt.empty?
        else
          last_answer = others.rindex { |m| m[:role] == "assistant" }
          others = others.drop(last_answer ? last_answer + 1 : 0)
        end
        llm_call.messages = others
      end

      def item_message(item)
        case get(item, :type)&.to_s
        when nil, "message" then {role: get(item, :role).to_s, content: content_text(get(item, :content))}
        when "function_call_output" then {role: "tool", content: content_text(get(item, :output))}
        when "function_call" then {role: "assistant", content: tool_call_json(get(item, :name), get(item, :arguments))}
        else {role: "", content: "[#{get(item, :type)}]"}
        end
      end

      # A chat message's text, with its tool calls as JSON.
      def message_text(message)
        calls = Array(get(message, :tool_calls)).map do |call|
          function = get(call, :function)
          tool_call_json(get(function, :name), get(function, :arguments))
        end
        text = [content_text(get(message, :content)), *calls].compact.reject(&:empty?)
        text.join("\n") unless text.empty?
      end

      def streamed_text(call)
        calls = call.tool_calls.values.map { |tool| tool_call_json(tool[:name], tool[:arguments]) }
        text = [call.text, *calls].reject(&:empty?)
        text.join("\n") unless text.empty?
      end

      # The reply's messages and function calls; reasoning is left out.
      def output_text(output)
        text = Array(output).filter_map do |item|
          case get(item, :type)&.to_s
          when "message" then content_text(get(item, :content))
          when "function_call" then tool_call_json(get(item, :name), get(item, :arguments))
          end
        end.reject(&:empty?)
        text.join("\n") unless text.empty?
      end

      # Text parts as they are. Images, audio and files are named by their
      # type only, so their data is never copied.
      def content_text(content)
        return content if content.nil? || content.is_a?(String)

        Array(content).map do |part|
          text = get(part, :text) || get(part, :refusal)
          text.is_a?(String) ? text : "[#{get(part, :type)}]"
        end.join("\n")
      end

      def tool_call_json(name, arguments)
        JSON.generate({"tool_call" => name.to_s, "arguments" => arguments.to_s})
      end

      # A field of the gem's models, or of a plain hash such as the request
      # body, which may have string keys.
      def get(object, key)
        case object
        when Hash then object.key?(key) ? object[key] : object[key.to_s]
        when ::OpenAI::Internal::Type::BaseModel then object.to_h[key]
        end
      end

      def dig(object, *keys)
        keys.reduce(object) { |value, key| key.is_a?(Integer) ? (value[key] if value.is_a?(Array)) : get(value, key) }
      end

      def recording?
        config.enabled && !(@sink || AgentTrail.writer).nil?
      end

      NO_USAGE = "agent_trail: a streamed chat completion reported no token counts; pass " \
        "stream_options: {include_usage: true} to have the API send them"
      private_constant :NO_USAGE

      def warn_once(key, message)
        return if @warned[key]

        @warned[key] = true
        logger.warn(message)
      end

      # The class only: a message from redact or the sink may quote the text.
      def warn_dropped(error)
        logger.warn("agent_trail dropped an OpenAI call: #{error.class}")
      end

      def config = @config || AgentTrail.config

      def logger
        @logger ||= Logger.new($stderr, progname: "agent_trail")
      end
    end
  end
end
