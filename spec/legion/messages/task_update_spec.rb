# frozen_string_literal: true

require 'spec_helper'
require 'legion/transport/messages/task_update'

RSpec.describe Legion::Transport::Messages::TaskUpdate do
  it 'retains native identity on the canonical update route' do
    msg = described_class.new(task_id: 12, status: 'task.completed', attempt_id: 'attempt-1', execution_token: 'token-1', encrypt: false)
    expect(Legion::JSON.load(msg.encode_message)).to include(task_id: 12, status: 'task.completed', attempt_id: 'attempt-1', execution_token: 'token-1')
    expect(msg.headers).to include(attempt_id: 'attempt-1', execution_token: 'token-1', task_protocol_version: 1)
    expect(msg.routing_key).to eq('task.update')
  end

  it 'rejects a missing or invalid logical task identifier before publication' do
    expect { described_class.new(task_id: nil, status: 'task.completed') }.to raise_error(Legion::Exception::InvalidTaskId)
    expect { described_class.new(task_id: 0, status: 'task.completed') }.to raise_error(Legion::Exception::InvalidTaskId)
  end

  it 'rejects a noncanonical status instead of publishing an unknown transition' do
    expect { described_class.new(task_id: 9, status: 'invalid.transition') }.to raise_error(Legion::Exception::InvalidTaskStatus)
  end
end
