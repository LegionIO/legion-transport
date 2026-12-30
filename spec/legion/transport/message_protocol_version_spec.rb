# frozen_string_literal: true

require 'spec_helper'

RSpec.describe 'Protocol version header' do
  around do |example|
    original = Legion::Settings[:transport][:messages][:protocol_version]
    Legion::Settings[:transport][:messages][:protocol_version] = 'configured-protocol'
    example.run
  ensure
    Legion::Settings[:transport][:messages][:protocol_version] = original
  end

  let(:message_class) do
    Class.new(Legion::Transport::Message) do
      def exchange = nil

      def routing_key = 'test.key'

      def valid? = true
    end
  end

  it 'uses the configured protocol version in outgoing headers' do
    msg = message_class.new(function: 'test')
    expect(msg.headers).to include('legion_protocol_version' => 'configured-protocol')
  end

  it 'includes x-legion-version when Legion::VERSION is loaded' do
    stub_const('Legion::VERSION', '1.9.99')
    msg = message_class.new(function: 'test')
    expect(msg.headers).to include('x-legion-version' => '1.9.99')
  end

  it 'preserves existing headers alongside protocol version' do
    msg = message_class.new(function: 'test', task_id: 42)
    hdrs = msg.headers
    expect(hdrs['legion_protocol_version']).to eq('configured-protocol')
    expect(hdrs[:task_id]).to eq(42)
  end

  it 'keeps native identity out of inferred Dynamic args while preserving explicit args and delayed options' do
    metadata = { task_id: 12, parent_id: 11, master_id: 10, chain_id: 4, relationship_id: 5,
                 attempt_id: 'attempt-1', execution_token: 'token-1', tenant_id: 'tenant-1',
                 message_id: 'message-1', correlation_id: 'correlation-1' }
    snapshot = { message_type: :dynamic, options: metadata.merge(function_id: 7, routing_key: 'orders.worker.execute', value: 2) }
    snapshot = Legion::JSON.load(Legion::JSON.dump(snapshot))
    [{ value: 2 }, { args: { value: 2 } }].each do |input|
      msg = Legion::Transport::Messages::Dynamic.new(**snapshot[:options].except(:value), **input, encrypt: false)
      allow(msg).to receive(:function).and_return(double(values: { name: 'execute' }))
      expect(Legion::JSON.load(msg.encode_message)).to include(metadata.merge(args: { value: 2 }))
      envelope = msg.publish_envelope_options(options: snapshot[:options])
      expect(envelope).to include(metadata.slice(:message_id, :correlation_id).merge(routing_key: 'orders.worker.execute'))
      expect(envelope[:headers]).to include(metadata.merge(task_protocol_version: 1))
    end
    expect(snapshot[:options]).to eq(metadata.merge(function_id: 7, routing_key: 'orders.worker.execute', value: 2))
  end
end
