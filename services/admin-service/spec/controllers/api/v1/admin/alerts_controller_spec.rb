require 'rails_helper'

RSpec.describe Api::V1::Admin::AlertsController do
  let(:firing_alert) do
    {
      status: 'firing',
      labels: {
        alertname: 'HighErrorRate',
        severity: 'critical',
        affected_service: 'file-service'
      },
      annotations: {
        summary: 'File service 5xx spike',
        description: 'Error rate exceeded 5% over 5 minutes',
        runbook_url: 'https://runbooks.otterworks.dev/file-service'
      }
    }
  end

  before do
    allow(AdminSettingsService).to receive(:auto_investigate_enabled?).and_return(true)
    allow(DevinSessionService).to receive(:create_session) do
      session_id = "devin-alert-#{SecureRandom.hex(4)}"
      { session_id: session_id, url: "https://app.devin.ai/sessions/#{session_id}" }
    end
  end

  describe 'alert secret verification' do
    around do |example|
      original = ENV.fetch('ALERT_WEBHOOK_SECRET', nil)
      ENV['ALERT_WEBHOOK_SECRET'] = 'super-secret-token'
      example.run
    ensure
      ENV['ALERT_WEBHOOK_SECRET'] = original
    end

    it 'returns 401 when no secret header is provided' do
      post :ingest, params: { alerts: [] }, as: :json
      expect(response).to have_http_status(:unauthorized)
      expect(JSON.parse(response.body)['error']).to eq('Unauthorized')
    end

    it 'returns 401 when X-Alert-Secret does not match' do
      request.headers['X-Alert-Secret'] = 'wrong-secret'
      post :ingest, params: { alerts: [] }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it 'allows requests with a valid X-Alert-Secret header' do
      request.headers['X-Alert-Secret'] = 'super-secret-token'
      post :ingest, params: { alerts: [] }, as: :json
      expect(response).to have_http_status(:ok)
    end

    it 'allows requests with a valid Bearer Authorization header' do
      request.headers['Authorization'] = 'Bearer super-secret-token'
      post :ingest, params: { alerts: [] }, as: :json
      expect(response).to have_http_status(:ok)
    end
  end

  describe 'POST #ingest' do
    it 'returns 400 when alerts array is missing' do
      post :ingest, params: { status: 'firing' }, as: :json
      expect(response).to have_http_status(:bad_request)
      expect(JSON.parse(response.body)['error']).to eq('Missing alerts array')
    end

    it 'creates an investigating incident and triggers a Devin session when auto_investigate is enabled' do
      expect do
        post :ingest, params: { alerts: [firing_alert] }, as: :json
      end.to change(Incident, :count).by(1)

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['received']).to eq(1)
      expect(body['processed']).to eq(1)
      expect(body['incidents'].first['devin_session']).to be true

      incident = Incident.last
      expect(incident.title).to eq('File service 5xx spike')
      expect(incident.severity).to eq('critical')
      expect(incident.status).to eq('investigating')
      expect(incident.affected_service).to eq('file-service')
      expect(incident.reporter_id).to be_nil
      expect(incident.devin_session_id).to start_with('devin-alert-')
      expect(incident.devin_session_status).to eq('running')
      expect(incident.description).to include('Error rate exceeded 5% over 5 minutes')
      expect(incident.description).to include('**Alert**: HighErrorRate')
      expect(incident.description).to include('**Runbook**: https://runbooks.otterworks.dev/file-service')
      expect(incident.description).to include('Grafana Unified Alerting')
    end

    it 'creates an open incident without triggering Devin when auto_investigate is disabled' do
      allow(AdminSettingsService).to receive(:auto_investigate_enabled?).and_return(false)

      expect do
        post :ingest, params: { alerts: [firing_alert] }, as: :json
      end.to change(Incident, :count).by(1)

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['incidents'].first['devin_session']).to be false

      incident = Incident.last
      expect(incident.status).to eq('open')
      expect(incident.devin_session_id).to be_nil
      expect(DevinSessionService).not_to have_received(:create_session)
    end

    it 'maps Grafana severity levels using SEVERITY_MAP and falls back to medium' do
      alerts = [
        { status: 'firing', labels: { alertname: 'A1', severity: 'warning', service: 'search-service' },
          annotations: { summary: 'Warn alert' } },
        { status: 'firing', labels: { alertname: 'A2', severity: 'info', affected_service: 'audit-service' },
          annotations: { summary: 'Info alert' } },
        { status: 'firing', labels: { alertname: 'A3', severity: 'unknown', affected_service: 'report-service' },
          annotations: { description: 'Fallback severity' } }
      ]

      expect do
        post :ingest, params: { alerts: alerts }, as: :json
      end.to change(Incident, :count).by(3)

      expect(Incident.find_by(affected_service: 'search-service').severity).to eq('medium')
      expect(Incident.find_by(affected_service: 'audit-service').severity).to eq('low')
      fallback_incident = Incident.find_by(affected_service: 'report-service')
      expect(fallback_incident.severity).to eq('medium')
      expect(fallback_incident.title).to eq('A3: report-service alert firing')
    end

    it 'deduplicates firing alerts when an active incident already exists for the service' do
      existing = create(:incident, :investigating, affected_service: 'file-service')

      expect do
        post :ingest, params: { alerts: [firing_alert] }, as: :json
      end.not_to change(Incident, :count)

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['processed']).to eq(1)
      expect(body['incidents'].first).to eq(
        'skipped' => true,
        'incident_id' => existing.id,
        'reason' => 'duplicate'
      )
    end

    it 'skips alerts with missing affected_service, non-firing status, or invalid service name' do
      alerts = [
        { status: 'firing', labels: { alertname: 'NoService' }, annotations: { summary: 'Missing' } },
        { status: 'pending', labels: { alertname: 'Pending', affected_service: 'file-service' } },
        { status: 'firing', labels: { alertname: 'BadService', affected_service: 'nonexistent-service' },
          annotations: { summary: 'Invalid service' } }
      ]

      expect do
        post :ingest, params: { alerts: alerts }, as: :json
      end.not_to change(Incident, :count)

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['received']).to eq(3)
      expect(body['processed']).to eq(0)
    end

    it 'auto-resolves an active incident when a resolved alert arrives' do
      incident = create(:incident, :investigating, affected_service: 'file-service')
      resolved_alert = {
        status: 'resolved',
        labels: { alertname: 'HighErrorRate', affected_service: 'file-service' }
      }

      post :ingest, params: { alerts: [resolved_alert] }, as: :json
      expect(response).to have_http_status(:ok)
      expect(incident.reload.status).to eq('resolved')
      expect(incident.resolved_at).to be_present
    end

    it 'handles resolved alerts gracefully when no active incident exists or service is blank' do
      alerts = [
        { status: 'resolved', labels: { alertname: 'NoMatch', affected_service: 'collab-service' } },
        { status: 'resolved', labels: { alertname: 'NoService' } }
      ]

      post :ingest, params: { alerts: alerts }, as: :json
      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body['processed']).to eq(0)
    end

    it 'logs and continues when auto-resolve raises InvalidTransitionError' do
      incident = create(:incident, :investigating, affected_service: 'file-service')
      relation = instance_double(ActiveRecord::Relation, first: incident)
      allow(Incident).to receive(:where).and_return(relation)
      allow(relation).to receive(:where).and_return(relation)
      allow(incident).to receive(:resolve!).and_raise(Incident::InvalidTransitionError, 'Already closed')

      post :ingest, params: {
        alerts: [{ status: 'resolved', labels: { alertname: 'HighErrorRate', affected_service: 'file-service' } }]
      }, as: :json

      expect(response).to have_http_status(:ok)
    end
  end
end
