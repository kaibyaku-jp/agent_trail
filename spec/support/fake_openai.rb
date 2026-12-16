# frozen_string_literal: true

require "json"
require "webrick"

# A local stand-in for the OpenAI API, so the real RubyLLM and openai gems can
# run end to end without a network or a key. It serves chat completions and
# the Responses API, and answers by what the request holds:
#
# - Chat completions: when it offers a tool named *research_agent it calls
#   that tool, after a tool result it gives the final answer, and otherwise
#   it answers straight away. A stream ends with a usage chunk only when
#   stream_options asks for it, as the real API does.
# - Responses: it answers with text; the model "incomplete" stops at
#   max_output_tokens.
# - Embeddings: one short vector, for checking what is not recorded.
#
# The model "missing" gets a 404, "overloaded" a 503, and "overloaded-once"
# a 503 on every other request; "slow" answers after two seconds. A chat
# stream for "role-first" sends, as the real API does, a chunk with only the
# role ROLE_GAP before the text, and one asking for n: 2 a second choice.
# Every response has an x-request-id header, REQUEST_ID. Streamed replies
# wait FIRST_CHUNK_DELAY before the first chunk.
class FakeOpenAI
  FIRST_CHUNK_DELAY = 0.2
  ROLE_GAP = 0.3
  REQUEST_ID = "req_fake_openai_1"
  ANSWER = "Order 7 was charged twice."
  USAGE = {
    prompt_tokens: 50, completion_tokens: 7, total_tokens: 57,
    prompt_tokens_details: {cached_tokens: 20}, completion_tokens_details: {reasoning_tokens: 3}
  }.freeze
  RESPONSE_USAGE = {
    input_tokens: 50, output_tokens: 7, total_tokens: 57,
    input_tokens_details: {cached_tokens: 20}, output_tokens_details: {reasoning_tokens: 3}
  }.freeze

  def initialize
    @requests = 0
    @server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    @server.mount_proc("/") { |req, res| respond(req.path, JSON.parse(req.body), res) }
    @thread = Thread.new { @server.start }
  end

  def base_url = "http://127.0.0.1:#{@server.config[:Port]}/v1"

  def stop
    @server.shutdown
    @thread.join
  end

  private

  def respond(path, request, res)
    res["x-request-id"] = REQUEST_ID
    case request["model"]
    when "missing" then return error(res, 404, "invalid_request_error", "The model `missing` does not exist")
    when "overloaded" then return error(res, 503, "server_error", "Overloaded")
    when "overloaded-once" then return error(res, 503, "server_error", "Overloaded") if (@requests += 1).odd?
    when "slow" then sleep 2
    end
    return embeddings(res) if path.end_with?("/embeddings")

    path.end_with?("/responses") ? respond_responses(request, res) : respond_chat(request, res)
  end

  def embeddings(res)
    res["Content-Type"] = "application/json"
    res.body = JSON.generate(object: "list", model: "e", data: [{object: "embedding", index: 0, embedding: [0.1]}],
      usage: {prompt_tokens: 1, total_tokens: 1})
  end

  def error(res, status, type, message)
    res.status = status
    res["Content-Type"] = "application/json"
    res.body = JSON.generate(error: {message: message, type: type, param: nil, code: nil})
  end

  def respond_chat(request, res)
    message = reply_for(request)
    finish_reason = message[:tool_calls] ? "tool_calls" : "stop"
    if request["stream"]
      stream_chat(request, message, finish_reason, res)
    else
      res["Content-Type"] = "application/json"
      res.body = JSON.generate(completion(request, choices: [{index: 0, message: message, finish_reason: finish_reason}], usage: USAGE))
    end
  end

  def reply_for(request)
    tool = Array(request["tools"]).map { |t| t.dig("function", "name") }.find { |name| name.end_with?("research_agent") }
    if request["messages"].last["role"] == "tool"
      {role: "assistant", content: "Your refund is on its way."}
    elsif tool
      call = {id: "call_1", type: "function", function: {name: tool, arguments: JSON.generate(task: "Find order 7")}}
      {role: "assistant", content: nil, tool_calls: [call]}
    else
      {role: "assistant", content: ANSWER}
    end
  end

  def stream_chat(request, message, finish_reason, res)
    sse(res) do |writer|
      delta = if message[:tool_calls]
        {role: "assistant", tool_calls: [message[:tool_calls].first.merge(index: 0)]}
      else
        {role: "assistant", content: message[:content]}
      end
      if request["model"] == "role-first"
        chunk(writer, request, choices: [{index: 0, delta: {role: "assistant", content: ""}}])
        sleep ROLE_GAP
        delta = delta.except(:role)
      end
      chunk(writer, request, choices: [{index: 0, delta: delta}])
      chunk(writer, request, choices: [{index: 1, delta: {role: "assistant", content: "No."}}]) if request["n"] == 2
      chunk(writer, request, choices: [{index: 1, delta: {}, finish_reason: "length"}]) if request["n"] == 2
      chunk(writer, request, choices: [{index: 0, delta: {}, finish_reason: finish_reason}])
      chunk(writer, request, choices: [], usage: USAGE) if request.dig("stream_options", "include_usage")
      writer.write("data: [DONE]\n\n")
    end
  end

  def chunk(writer, request, **fields)
    writer.write("data: #{JSON.generate(completion(request, object: "chat.completion.chunk", **fields))}\n\n")
  end

  def completion(request, object: "chat.completion", **fields)
    {id: "chatcmpl-1", object: object, created: 0, model: request["model"], **fields}
  end

  def respond_responses(request, res)
    if request["stream"]
      sse(res) do |writer|
        event(writer, "response.created", response: response(request, status: "in_progress", output: [], usage: nil))
        ANSWER.split(/(?<= )/).each do |delta|
          event(writer, "response.output_text.delta", item_id: "msg_1", output_index: 0, content_index: 0, delta: delta)
        end
        done = response(request)
        event(writer, "response.#{done[:status]}", response: done)
      end
    else
      res["Content-Type"] = "application/json"
      res.body = JSON.generate(response(request))
    end
  end

  def response(request, status: nil, **fields)
    incomplete = request["model"] == "incomplete"
    status ||= incomplete ? "incomplete" : "completed"
    text = {type: "output_text", text: ANSWER, annotations: []}
    {
      id: "resp_1", object: "response", created_at: 0, model: request["model"], status: status,
      incomplete_details: (incomplete && status != "in_progress") ? {reason: "max_output_tokens"} : nil,
      output: [{type: "message", id: "msg_1", status: "completed", role: "assistant", content: [text]}],
      usage: RESPONSE_USAGE, parallel_tool_calls: true, tool_choice: "auto", tools: [], **fields
    }
  end

  def event(writer, type, **fields)
    @sequence = (@sequence || 0) + 1
    writer.write("event: #{type}\ndata: #{JSON.generate(type: type, sequence_number: @sequence, **fields)}\n\n")
  end

  def sse(res)
    res["Content-Type"] = "text/event-stream"
    res.chunked = true
    reader, writer = IO.pipe
    res.body = reader
    Thread.new do
      sleep FIRST_CHUNK_DELAY
      yield writer
    ensure
      writer.close
    end
  end
end
