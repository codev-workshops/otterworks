require 'rails_helper'

RSpec.describe ChaosProbeService do
  describe '.build_multipart_request' do
    it 'builds a multipart/form-data POST request with a dummy file payload' do
      uri = URI.parse('http://file-service:8082/api/v1/files/upload')
      req = described_class.build_multipart_request(uri)

      expect(req).to be_a(Net::HTTP::Post)
      expect(req.path).to eq('/api/v1/files/upload')
      expect(req['Content-Type']).to match(%r{\Amultipart/form-data; boundary=chaos-probe-[0-9a-f]{16}\z})

      boundary = req['Content-Type'].split('boundary=').last
      expect(req.body).to include("--#{boundary}\r\n")
      expect(req.body).to include('name="file"; filename="probe.txt"')
      expect(req.body).to include("chaos probe\r\n")
      expect(req.body).to end_with("--#{boundary}--\r\n")
    end
  end

  describe '.build_sqs_request' do
    it 'builds an SQS SendMessage POST request with an integer timestamp' do
      uri = URI.parse('http://localstack:4566/000000000000/otterworks-notifications')
      req = described_class.build_sqs_request(uri)

      expect(req).to be_a(Net::HTTP::Post)
      expect(req.path).to eq('/000000000000/otterworks-notifications')
      expect(req['Content-Type']).to eq('application/x-www-form-urlencoded')

      params = URI.decode_www_form(req.body).to_h
      expect(params['Action']).to eq('SendMessage')
      expect(params['Version']).to eq('2012-11-05')

      message = JSON.parse(params['MessageBody'])
      expect(message['eventType']).to eq('file_shared')
      expect(message['timestamp']).to be_a(Integer)
      expect(message['fileId']).to be_present
    end
  end

  describe '.fire_probe' do
    let(:http_double) { instance_double(Net::HTTP) }
    let(:ok_response) { Net::HTTPOK.new('1.1', '200', 'OK') }

    before do
      allow(Net::HTTP).to receive(:new).and_return(http_double)
      allow(http_double).to receive(:open_timeout=).with(3)
      allow(http_double).to receive(:read_timeout=)
    end

    it 'sends a GET request with headers and default timeout' do
      captured_request = nil
      allow(http_double).to receive(:request) do |req|
        captured_request = req
        ok_response
      end

      result = described_class.fire_probe(described_class::SERVICE_PROBES['search-service'])

      expect(result).to eq(ok_response)
      expect(http_double).to have_received(:read_timeout=).with(3)
      expect(captured_request).to be_a(Net::HTTP::Get)
      expect(captured_request.path).to eq('/api/v1/search/suggest?q=test')
      expect(captured_request['X-User-ID']).to eq('chaos-probe')
    end

    it 'uses custom read_timeout when configured' do
      allow(http_double).to receive(:request).and_return(ok_response)

      described_class.fire_probe(described_class::SERVICE_PROBES['document-service'])
      expect(http_double).to have_received(:read_timeout=).with(8)
    end

    it 'sends a multipart POST request for :multipart method' do
      captured_request = nil
      allow(http_double).to receive(:request) do |req|
        captured_request = req
        ok_response
      end

      described_class.fire_probe(described_class::SERVICE_PROBES['file-service'])

      expect(captured_request).to be_a(Net::HTTP::Post)
      expect(captured_request['Content-Type']).to start_with('multipart/form-data;')
      expect(captured_request['X-User-ID']).to eq('00000000-0000-0000-0000-000000000001')
    end

    it 'sends an SQS POST request for :sqs method' do
      captured_request = nil
      allow(http_double).to receive(:request) do |req|
        captured_request = req
        ok_response
      end

      described_class.fire_probe(described_class::SERVICE_PROBES['notification-service'])

      expect(captured_request).to be_a(Net::HTTP::Post)
      expect(captured_request['Content-Type']).to eq('application/x-www-form-urlencoded')
    end

    it 'sends a plain POST request with body for :post method' do
      captured_request = nil
      allow(http_double).to receive(:request) do |req|
        captured_request = req
        ok_response
      end

      described_class.fire_probe(
        url: 'http://example.test:8080/probe',
        method: :post,
        body: '{"ping":true}',
        headers: { 'X-Custom' => '1' }
      )

      expect(captured_request).to be_a(Net::HTTP::Post)
      expect(captured_request.body).to eq('{"ping":true}')
      expect(captured_request['X-Custom']).to eq('1')
    end

    it 'rescues StandardError and returns nil' do
      allow(http_double).to receive(:request).and_raise(Errno::ECONNREFUSED, 'connection refused')

      expect(described_class.fire_probe(described_class::SERVICE_PROBES['search-service'])).to be_nil
    end
  end

  describe '.start' do
    it 'returns nil immediately for an unknown service' do
      allow(Thread).to receive(:new)
      expect(described_class.start(service: 'unknown-service', redis_key: 'chaos:unknown')).to be_nil
      expect(Thread).not_to have_received(:new)
    end

    it 'fires probes while the Redis key exists and closes Redis on exit' do
      redis_double = instance_double(Redis, close: nil)
      allow(Redis).to receive(:new).and_return(redis_double)
      allow(redis_double).to receive(:exists?).with('chaos:search').and_return(true, false)
      allow(described_class).to receive(:fire_probe)
      allow(described_class).to receive(:sleep)

      thread = described_class.start(service: 'search-service', redis_key: 'chaos:search')
      thread.join

      expect(described_class).to have_received(:fire_probe).exactly(described_class::PROBE_BATCH).times
      expect(redis_double).to have_received(:close)
    end

    it 'logs thread errors and still closes Redis' do
      redis_double = instance_double(Redis, close: nil)
      allow(Redis).to receive(:new).and_return(redis_double)
      allow(redis_double).to receive(:exists?).and_raise(Redis::CannotConnectError, 'redis down')

      thread = described_class.start(service: 'search-service', redis_key: 'chaos:search')
      thread.join

      expect(redis_double).to have_received(:close)
    end
  end
end
