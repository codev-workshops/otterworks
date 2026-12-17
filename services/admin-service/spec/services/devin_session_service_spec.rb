require 'rails_helper'

RSpec.describe DevinSessionService do
  let(:incident) do
    build(
      :incident,
      title: 'High latency on document-service',
      description: 'P95 exceeded 4 seconds',
      severity: 'high',
      affected_service: 'document-service'
    )
  end

  around do |example|
    orig_key = ENV.fetch('DEVIN_API_KEY', nil)
    orig_org = ENV.fetch('DEVIN_ORG_ID', nil)
    example.run
  ensure
    ENV['DEVIN_API_KEY'] = orig_key
    ENV['DEVIN_ORG_ID'] = orig_org
  end

  describe '.create_session' do
    it 'returns nil without making an HTTP call when credentials are missing' do
      ENV['DEVIN_API_KEY'] = nil
      ENV['DEVIN_ORG_ID'] = nil
      allow(Net::HTTP).to receive(:new)

      expect(described_class.create_session(incident: incident)).to be_nil
      expect(Net::HTTP).not_to have_received(:new)
    end

    it 'returns nil when only DEVIN_API_KEY is set' do
      ENV['DEVIN_API_KEY'] = 'test-key'
      ENV['DEVIN_ORG_ID'] = nil

      expect(described_class.create_session(incident: incident)).to be_nil
    end

    context 'when credentials are configured' do
      let(:http_double) { instance_double(Net::HTTP) }

      before do
        ENV['DEVIN_API_KEY'] = 'test-api-key'
        ENV['DEVIN_ORG_ID'] = 'org-123'
        allow(Net::HTTP).to receive(:new).with('api.devin.ai', 443).and_return(http_double)
        allow(http_double).to receive(:use_ssl=).with(true)
        allow(http_double).to receive(:open_timeout=).with(10)
        allow(http_double).to receive(:read_timeout=).with(30)
      end

      it 'posts the incident prompt and parses session_id and url on 2xx' do
        captured_request = nil
        response = Net::HTTPOK.new('1.1', '200', 'OK')
        allow(response).to receive(:body).and_return(
          { session_id: 'devin-999', url: 'https://app.devin.ai/sessions/devin-999' }.to_json
        )
        allow(http_double).to receive(:request) do |req|
          captured_request = req
          response
        end

        result = described_class.create_session(incident: incident)

        expect(result).to eq(session_id: 'devin-999', url: 'https://app.devin.ai/sessions/devin-999')
        expect(captured_request.path).to eq('/v3/organizations/org-123/sessions')
        expect(captured_request['Authorization']).to eq('Bearer test-api-key')
        expect(captured_request['Content-Type']).to eq('application/json')

        prompt = JSON.parse(captured_request.body)['prompt']
        expect(prompt).to include('High latency on document-service')
        expect(prompt).to include('high')
        expect(prompt).to include('document-service')
        expect(prompt).to include('P95 exceeded 4 seconds')
      end

      it 'uses Unknown in prompt when affected_service is blank' do
        incident.affected_service = nil
        captured_request = nil
        response = Net::HTTPOK.new('1.1', '200', 'OK')
        allow(response).to receive(:body).and_return({ session_id: 's1', url: 'https://app.devin.ai/s1' }.to_json)
        allow(http_double).to receive(:request) do |req|
          captured_request = req
          response
        end

        described_class.create_session(incident: incident)
        prompt = JSON.parse(captured_request.body)['prompt']
        expect(prompt).to include('**Affected Service**: Unknown')
      end

      it 'returns nil on non-2xx responses' do
        response = Net::HTTPInternalServerError.new('1.1', '500', 'Internal Server Error')
        allow(response).to receive(:body).and_return('upstream error')
        allow(http_double).to receive(:request).and_return(response)

        expect(described_class.create_session(incident: incident)).to be_nil
      end

      it 'returns nil when the HTTP request raises an exception' do
        allow(http_double).to receive(:request).and_raise(Errno::ECONNREFUSED, 'connection refused')

        expect(described_class.create_session(incident: incident)).to be_nil
      end
    end
  end

  describe '.get_session' do
    it 'returns nil when credentials or session_id are missing' do
      ENV['DEVIN_API_KEY'] = 'test-key'
      ENV['DEVIN_ORG_ID'] = 'org-123'
      expect(described_class.get_session(session_id: nil)).to be_nil

      ENV['DEVIN_API_KEY'] = nil
      expect(described_class.get_session(session_id: 'sess-1')).to be_nil
    end

    context 'when credentials are configured' do
      let(:http_double) { instance_double(Net::HTTP) }

      before do
        ENV['DEVIN_API_KEY'] = 'test-api-key'
        ENV['DEVIN_ORG_ID'] = 'org-123'
        allow(Net::HTTP).to receive(:new).with('api.devin.ai', 443).and_return(http_double)
        allow(http_double).to receive(:use_ssl=).with(true)
        allow(http_double).to receive(:open_timeout=).with(10)
        allow(http_double).to receive(:read_timeout=).with(30)
      end

      it 'fetches and parses status and url on 2xx' do
        captured_request = nil
        response = Net::HTTPOK.new('1.1', '200', 'OK')
        allow(response).to receive(:body).and_return(
          { status: 'running', url: 'https://app.devin.ai/sessions/sess-1' }.to_json
        )
        allow(http_double).to receive(:request) do |req|
          captured_request = req
          response
        end

        result = described_class.get_session(session_id: 'sess-1')

        expect(result).to eq(status: 'running', url: 'https://app.devin.ai/sessions/sess-1')
        expect(captured_request.path).to eq('/v3/organizations/org-123/sessions/sess-1')
        expect(captured_request['Authorization']).to eq('Bearer test-api-key')
      end

      it 'falls back to status_enum when status is absent' do
        response = Net::HTTPOK.new('1.1', '200', 'OK')
        allow(response).to receive(:body).and_return(
          { status_enum: 'blocked', url: 'https://app.devin.ai/sessions/sess-2' }.to_json
        )
        allow(http_double).to receive(:request).and_return(response)

        result = described_class.get_session(session_id: 'sess-2')
        expect(result).to eq(status: 'blocked', url: 'https://app.devin.ai/sessions/sess-2')
      end

      it 'returns nil on non-2xx responses' do
        response = Net::HTTPNotFound.new('1.1', '404', 'Not Found')
        allow(response).to receive(:body).and_return('not found')
        allow(http_double).to receive(:request).and_return(response)

        expect(described_class.get_session(session_id: 'missing')).to be_nil
      end

      it 'returns nil when JSON parsing or HTTP fails' do
        response = Net::HTTPOK.new('1.1', '200', 'OK')
        allow(response).to receive(:body).and_return('not valid json')
        allow(http_double).to receive(:request).and_return(response)

        expect(described_class.get_session(session_id: 'sess-1')).to be_nil
      end
    end
  end
end
