require 'rails_helper'

RSpec.describe Api::V1::Admin::IncidentsController do
  let(:admin_user_id) { SecureRandom.uuid }

  before { set_jwt_env(request, user_id: admin_user_id) }

  describe 'GET #index' do
    let!(:open_low) { create(:incident, status: 'open', severity: 'low', created_at: 3.hours.ago) }
    let!(:investigating_high) { create(:incident, :investigating, severity: 'high', created_at: 2.hours.ago) }
    let!(:resolved_critical) { create(:incident, :resolved, severity: 'critical', created_at: 1.hour.ago) }

    it 'returns paginated incidents ordered by created_at desc with serializer fields' do
      get :index
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['total']).to eq(3)
      expect(body['page']).to eq(1)
      expect(body['per_page']).to eq(20)
      expect(body['incidents'].pluck('id')).to eq([resolved_critical.id, investigating_high.id, open_low.id])
      expect(body['incidents'].first['active']).to be false
      expect(body['incidents'].last['active']).to be true
    end

    it 'filters by status' do
      get :index, params: { status: 'investigating' }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['incidents'].pluck('id')).to eq([investigating_high.id])
    end

    it 'filters by severity' do
      get :index, params: { severity: 'critical' }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['incidents'].pluck('id')).to eq([resolved_critical.id])
    end

    it 'filters active incidents when active=true' do
      get :index, params: { active: 'true' }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['incidents'].pluck('id')).to contain_exactly(open_low.id, investigating_high.id)
    end

    it 'paginates results' do
      get :index, params: { page: 2, per_page: 2 }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['incidents'].length).to eq(1)
      expect(body['total']).to eq(3)
      expect(body['page']).to eq(2)
      expect(body['per_page']).to eq(2)
    end
  end

  describe 'GET #show' do
    it 'returns the serialized incident' do
      incident = create(:incident)
      get :show, params: { id: incident.id }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['id']).to eq(incident.id)
      expect(body['title']).to eq(incident.title)
      expect(body['active']).to be true
    end

    it 'returns 404 for unknown incident' do
      get :show, params: { id: SecureRandom.uuid }
      expect(response).to have_http_status(:not_found)
    end

    it 'refreshes Devin session status for an active incident with a session' do
      incident = create(:incident, :investigating, :with_devin_session)
      allow(DevinSessionService).to receive(:get_session)
        .with(session_id: incident.devin_session_id)
        .and_return(status: 'finished', url: 'https://app.devin.ai/sessions/updated')

      get :show, params: { id: incident.id }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['devin_session_status']).to eq('finished')
      expect(body['devin_session_url']).to eq('https://app.devin.ai/sessions/updated')
    end

    it 'keeps existing devin_session_url when refresh returns nil url' do
      incident = create(:incident, :investigating, :with_devin_session)
      original_url = incident.devin_session_url
      allow(DevinSessionService).to receive(:get_session)
        .with(session_id: incident.devin_session_id)
        .and_return(status: 'blocked', url: nil)

      get :show, params: { id: incident.id }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['devin_session_status']).to eq('blocked')
      expect(body['devin_session_url']).to eq(original_url)
    end

    it 'does not refresh Devin session for resolved incidents' do
      incident = create(:incident, :resolved, :with_devin_session)
      allow(DevinSessionService).to receive(:get_session)

      get :show, params: { id: incident.id }
      expect(response).to have_http_status(:ok)
      expect(DevinSessionService).not_to have_received(:get_session)
    end
  end

  describe 'POST #create' do
    let(:valid_params) do
      {
        incident: {
          title: 'High 5xx rate on file-service',
          description: 'Upload endpoint returning 500 errors',
          severity: 'high',
          affected_service: 'file-service'
        }
      }
    end

    it 'creates an incident, triggers a Devin session, and writes an audit log' do
      allow(DevinSessionService).to receive(:create_session).and_return(
        session_id: 'sess-123',
        url: 'https://app.devin.ai/sessions/sess-123'
      )

      expect do
        post :create, params: valid_params
      end.to change(Incident, :count).by(1).and change(AuditLog, :count).by(1)

      expect(response).to have_http_status(:created)
      body = JSON.parse(response.body)
      expect(body['status']).to eq('investigating')
      expect(body['reporter_id']).to eq(admin_user_id)
      expect(body['devin_session_id']).to eq('sess-123')
      expect(body['devin_session_url']).to eq('https://app.devin.ai/sessions/sess-123')
      expect(body['devin_session_status']).to eq('running')
      expect(AuditLog.last.action).to eq('incident.created')
    end

    it 'creates an incident even when Devin session creation returns nil' do
      allow(DevinSessionService).to receive(:create_session).and_return(nil)

      expect do
        post :create, params: valid_params
      end.to change(Incident, :count).by(1).and change(AuditLog, :count).by(1)

      expect(response).to have_http_status(:created)
      body = JSON.parse(response.body)
      expect(body['devin_session_id']).to be_nil
      expect(body['devin_session_status']).to be_nil
    end

    it 'returns 422 for invalid params' do
      allow(DevinSessionService).to receive(:create_session)

      expect do
        post :create, params: { incident: { title: '', description: '', severity: 'invalid' } }
      end.not_to change(Incident, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      body = JSON.parse(response.body)
      expect(body['error']).to eq('Validation failed')
      expect(body['details']).to be_an(Array).and be_present
    end
  end

  describe 'PUT #update' do
    it 'transitions open to investigating and logs audit entry' do
      incident = create(:incident, status: 'open')

      expect do
        put :update, params: { id: incident.id, incident: { status: 'investigating' } }
      end.to change(AuditLog, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(incident.reload.status).to eq('investigating')
      expect(AuditLog.last.action).to eq('incident.investigating')
    end

    it 'transitions investigating to resolved and sets resolved_at' do
      incident = create(:incident, :investigating)

      put :update, params: { id: incident.id, incident: { status: 'resolved' } }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['status']).to eq('resolved')
      expect(body['resolved_at']).to be_present
      expect(body['active']).to be false
    end

    it 'transitions resolved to closed and sets closed_at' do
      incident = create(:incident, :resolved)

      put :update, params: { id: incident.id, incident: { status: 'closed' } }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['status']).to eq('closed')
      expect(body['closed_at']).to be_present
    end

    it 'returns 422 for invalid status transitions' do
      incident = create(:incident, status: 'open')

      put :update, params: { id: incident.id, incident: { status: 'closed' } }
      expect(response).to have_http_status(:unprocessable_entity)
      body = JSON.parse(response.body)
      expect(body['error']).to eq('Invalid status transition')
      expect(body['details']).to include("Cannot transition from 'open' to 'closed'")
    end

    it 'rescues InvalidTransitionError with 422' do
      incident = create(:incident, :investigating)
      allow(Incident).to receive(:find).with(incident.id).and_return(incident)
      allow(incident).to receive(:resolve!).and_raise(Incident::InvalidTransitionError, 'Transition failed')

      put :update, params: { id: incident.id, incident: { status: 'resolved' } }
      expect(response).to have_http_status(:unprocessable_entity)
      body = JSON.parse(response.body)
      expect(body['error']).to eq('Invalid status transition')
      expect(body['details']).to eq('Transition failed')
    end
  end

  describe 'DELETE #destroy' do
    it 'deletes an incident without an active Devin session and logs audit entry' do
      incident = create(:incident, :with_finished_devin_session)

      expect do
        delete :destroy, params: { id: incident.id }
      end.to change(Incident, :count).by(-1).and change(AuditLog, :count).by(1)

      expect(response).to have_http_status(:no_content)
      expect(AuditLog.last.action).to eq('incident.deleted')
    end

    it 'returns 409 Conflict when the incident has an active Devin session' do
      incident = create(:incident, :with_devin_session)

      expect do
        delete :destroy, params: { id: incident.id }
      end.not_to change(Incident, :count)

      expect(response).to have_http_status(:conflict)
      body = JSON.parse(response.body)
      expect(body['error']).to eq('Cannot delete incident with an active Devin session')
      expect(body['details']).to include(incident.devin_session_id)
    end
  end

  describe 'POST #trigger_session' do
    it 'creates a Devin session for an incident without one' do
      incident = create(:incident)
      allow(DevinSessionService).to receive(:create_session).with(incident: incident).and_return(
        session_id: 'sess-triggered',
        url: 'https://app.devin.ai/sessions/sess-triggered'
      )

      post :trigger_session, params: { id: incident.id }
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['devin_session_id']).to eq('sess-triggered')
      expect(body['devin_session_status']).to eq('running')
    end

    it 'returns 422 when the incident already has a Devin session' do
      incident = create(:incident, :with_devin_session)

      post :trigger_session, params: { id: incident.id }
      expect(response).to have_http_status(:unprocessable_entity)
      body = JSON.parse(response.body)
      expect(body['error']).to eq('Incident already has a Devin session')
    end

    it 'returns 503 when DevinSessionService fails to create a session' do
      incident = create(:incident)
      allow(DevinSessionService).to receive(:create_session).with(incident: incident).and_return(nil)

      post :trigger_session, params: { id: incident.id }
      expect(response).to have_http_status(:service_unavailable)
      body = JSON.parse(response.body)
      expect(body['error']).to eq('Failed to create Devin session')
    end
  end
end
