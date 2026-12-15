# frozen_string_literal: true

require "json"
require "webrick"

# A local stand-in for the OpenAI chat completions API, so the real RubyLLM gem
# can run end to end without a network or a key. It answers by what the request
# holds: when it offers a tool named *research_agent it calls that tool, after a tool
# result it gives the final answer, and otherwise it answers straight away.
# Streamed replies wait FIRST_CHUNK_DELAY before the first chunk.
class FakeOpenAI
  FIRST_CHUNK_DELAY = 0.2
  USAGE = {prompt_tokens: 50, completion_tokens: 7, total_tokens: 57}.freeze

  def initialize
    @server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    @server.mount_proc("/") { |req, res| respond(JSON.parse(req.body), res) }
    @thread = Thread.new { @server.start }
  end

  def base_url = "http://127.0.0.1:#{@server.config[:Port]}/v1"

  def stop
    @server.shutdown
    @thread.join
  end

  private

  def respond(request, res)
    message = reply_for(request)
    finish_reason = message[:tool_calls] ? "tool_calls" : "stop"
    if request["stream"]
      stream(request, message, finish_reason, res)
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
      {role: "assistant", content: "Order 7 was charged twice."}
    end
  end

  def stream(request, message, finish_reason, res)
    res["Content-Type"] = "text/event-stream"
    res.chunked = true
    reader, writer = IO.pipe
    res.body = reader
    Thread.new do
      sleep FIRST_CHUNK_DELAY
      delta = if message[:tool_calls]
        {role: "assistant", tool_calls: [message[:tool_calls].first.merge(index: 0)]}
      else
        {role: "assistant", content: message[:content]}
      end
      chunk(writer, request, choices: [{index: 0, delta: delta}])
      chunk(writer, request, choices: [{index: 0, delta: {}, finish_reason: finish_reason}], usage: USAGE)
      writer.write("data: [DONE]\n\n")
    ensure
      writer.close
    end
  end

  def chunk(writer, request, **fields)
    writer.write("data: #{JSON.generate(completion(request, object: "chat.completion.chunk", **fields))}\n\n")
  end

  def completion(request, object: "chat.completion", **fields)
    {id: "chatcmpl-1", object: object, model: request["model"], **fields}
  end
end
