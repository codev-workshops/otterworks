require 'rails_helper'

RSpec.describe JwtAuthenticator do
  let(:downstream_app) { ->(env) { [200, { 'Content-Type' => 'application/json' }, [env.to_json]] } }
  let(:middleware) { described_class.new(downstream_app) }
  let(:jwt_secret) { Rails.application.secrets.jwt_secret }

  def build_env(path, auth_header: nil)
    env = Rack::MockRequest.env_for(path)
    env['HTTP_AUTHORIZATION'] = auth_header if auth_header
    env
  end

  describe 'excluded paths' do
    described_class::EXCLUDED_PATHS.each do |excluded_path|
      it "bypasses authentication for #{excluded_path}" do
        status, = middleware.call(build_env(excluded_path))
        expect(status).to eq(200)
      end
    end
  end

  describe 'missing or malformed Authorization header' do
    it 'returns 401 when Authorization header is missing' do
      status, headers, body = middleware.call(build_env('/api/v1/admin/incidents'))
      expect(status).to eq(401)
      expect(headers['Content-Type']).to eq('application/json')
      expect(JSON.parse(body.first)['error']).to eq('Missing authorization token')
    end

    it 'returns 401 when Authorization header does not use Bearer scheme' do
      status, _, body = middleware.call(
        build_env('/api/v1/admin/incidents', auth_header: 'Basic dXNlcjpwYXNz')
      )
      expect(status).to eq(401)
      expect(JSON.parse(body.first)['error']).to eq('Missing authorization token')
    end
  end

  describe 'invalid or expired tokens' do
    it 'returns 401 for an expired token' do
      payload = { sub: 'user-1', email: 'a@b.com', role: 'admin', exp: 1.hour.ago.to_i }
      token = JWT.encode(payload, jwt_secret, 'HS256')

      status, _, body = middleware.call(
        build_env('/api/v1/admin/incidents', auth_header: "Bearer #{token}")
      )
      expect(status).to eq(401)
      expect(JSON.parse(body.first)['error']).to eq('Invalid or expired token')
    end

    it 'returns 401 for a token signed with the wrong secret' do
      payload = { sub: 'user-1', email: 'a@b.com', role: 'admin', exp: 1.hour.from_now.to_i }
      token = JWT.encode(payload, 'wrong-secret', 'HS256')

      status, _, body = middleware.call(
        build_env('/api/v1/admin/incidents', auth_header: "Bearer #{token}")
      )
      expect(status).to eq(401)
      expect(JSON.parse(body.first)['error']).to eq('Invalid or expired token')
    end

    it 'returns 401 for a malformed JWT string' do
      status, _, body = middleware.call(
        build_env('/api/v1/admin/incidents', auth_header: 'Bearer not.a.valid.jwt')
      )
      expect(status).to eq(401)
      expect(JSON.parse(body.first)['error']).to eq('Invalid or expired token')
    end

    it 'returns 401 for an unsupported signing algorithm' do
      payload = { sub: 'user-1', email: 'a@b.com', role: 'admin', exp: 1.hour.from_now.to_i }
      token = JWT.encode(payload, jwt_secret, 'HS512')

      status, _, body = middleware.call(
        build_env('/api/v1/admin/incidents', auth_header: "Bearer #{token}")
      )
      expect(status).to eq(401)
      expect(JSON.parse(body.first)['error']).to eq('Invalid or expired token')
    end
  end

  describe 'valid tokens' do
    %w[HS256 HS384].each do |algorithm|
      it "accepts a valid #{algorithm} token and populates jwt.* env keys" do
        payload = {
          sub: 'user-42',
          email: 'admin@otterworks.com',
          role: 'super_admin',
          exp: 1.hour.from_now.to_i
        }
        token = JWT.encode(payload, jwt_secret, algorithm)
        env = build_env('/api/v1/admin/incidents', auth_header: "Bearer #{token}")

        status, = middleware.call(env)
        expect(status).to eq(200)
        expect(env['jwt.user_id']).to eq('user-42')
        expect(env['jwt.user_email']).to eq('admin@otterworks.com')
        expect(env['jwt.user_role']).to eq('super_admin')
        expect(env['jwt.payload']).to include('sub' => 'user-42', 'email' => 'admin@otterworks.com')
      end
    end
  end
end
