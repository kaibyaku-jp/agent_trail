# frozen_string_literal: true

require "json"
require "webrick"

# A local stand-in for Anthropic's Messages API, so the real anthropic gem
# can run end to end without a network or a key. It answers by what the
# request holds: when it offers a tool and the last message is not a tool
# result it calls the tool, and otherwise it answers. The model "overloaded"
# gets a 529, and "overloaded-once" a 529 on every other request. Each
# response has a request-id header, REQUEST_ID. Streamed replies wait FIRST_CHUNK_DELAY before the first event.
class FakeAnthropic
  FIRST_CHUNK_DELAY = 0.2
  USAGE = {input_tokens: 50, output_tokens: 7, cache_read_input_tokens: 10, cache_creation_input_tokens: 0}.freeze
  ANSWER = "Order 7 was charged twice."
  REQUEST_ID = "req_fake_1"

  def initialize
    @requests = 0
    @server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    @server.mount_proc("/") { |req, res| respond(JSON.parse(req.body), res) }
    @thread = Thread.new { @server.start }
  end

  def base_url = "http://127.0.0.1:#{@server.config[:Port]}"

  def stop
    @server.shutdown
    @thread.join
  end

  private

  def respond(request, res)
    res["request-id"] = REQUEST_ID
    return overloaded(res) if request["model"] == "overloaded"
    return overloaded(res) if request["model"] == "overloaded-once" && (@requests += 1).odd?

    message = reply_for(request)
    if request["stream"]
      stream(message, res)
    else
      res["Content-Type"] = "application/json"
      res.body = JSON.generate(message)
    end
  end

  def overloaded(res)
    res.status = 529
    res["Content-Type"] = "application/json"
    res.body = JSON.generate(type: "error", error: {type: "overloaded_error", message: "Overloaded"})
  end

  def reply_for(request)
    tool = Array(request["tools"]).first&.dig("name")
    last = request["messages"].last["content"]
    answered = last.is_a?(Array) && last.any? { |block| block["type"] == "tool_result" }
    content = if tool && !answered
      [{type: "tool_use", id: "toolu_1", name: tool, input: {id: 7}}]
    else
      [{type: "text", text: ANSWER}]
    end
    {
      id: "msg_1", type: "message", role: "assistant", model: request["model"], content: content,
      stop_reason: (content.first[:type] == "tool_use") ? "tool_use" : "end_turn", stop_sequence: nil, usage: USAGE
    }
  end

  def stream(message, res)
    res["Content-Type"] = "text/event-stream"
    res.chunked = true
    reader, writer = IO.pipe
    res.body = reader
    Thread.new do
      sleep FIRST_CHUNK_DELAY
      block = message[:content].first
      event(writer, "message_start", message: message.merge(content: [], stop_reason: nil, usage: USAGE.merge(output_tokens: 1)))
      if block[:type] == "tool_use"
        event(writer, "content_block_start", index: 0, content_block: block.merge(input: {}))
        event(writer, "content_block_delta", index: 0, delta: {type: "input_json_delta", partial_json: JSON.generate(block[:input])})
      else
        event(writer, "content_block_start", index: 0, content_block: {type: "text", text: ""})
        event(writer, "content_block_delta", index: 0, delta: {type: "text_delta", text: block[:text]})
      end
      event(writer, "content_block_stop", index: 0)
      event(writer, "message_delta", delta: {stop_reason: message[:stop_reason], stop_sequence: nil}, usage: {output_tokens: 7})
      event(writer, "message_stop")
    ensure
      writer.close
    end
  end

  def event(writer, type, **data)
    writer.write("event: #{type}\ndata: #{JSON.generate(data.merge(type: type))}\n\n")
  end
end
