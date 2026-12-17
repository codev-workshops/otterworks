require 'rails_helper'

RSpec.describe Incident do
  describe 'validations' do
    it { is_expected.to validate_presence_of(:title) }
    it { is_expected.to validate_length_of(:title).is_at_most(255) }
    it { is_expected.to validate_presence_of(:description) }
    it { is_expected.to validate_presence_of(:severity) }
    it { is_expected.to validate_inclusion_of(:severity).in_array(described_class::SEVERITIES) }
    it { is_expected.to validate_presence_of(:status) }
    it { is_expected.to validate_inclusion_of(:status).in_array(described_class::STATUSES) }
    it { is_expected.to validate_inclusion_of(:affected_service).in_array(described_class::AFFECTED_SERVICES).allow_blank }

    it 'allows blank affected_service' do
      incident = build(:incident, affected_service: nil)
      expect(incident).to be_valid
    end

    it 'rejects unknown affected_service' do
      incident = build(:incident, affected_service: 'unknown-service')
      expect(incident).not_to be_valid
      expect(incident.errors[:affected_service]).to be_present
    end
  end

  describe 'scopes' do
    let!(:open_incident) { create(:incident, status: 'open', severity: 'low') }
    let!(:investigating_incident) { create(:incident, :investigating, severity: 'high') }
    let!(:resolved_incident) { create(:incident, :resolved, severity: 'critical') }
    let!(:closed_incident) { create(:incident, :closed, severity: 'medium') }

    describe '.by_status' do
      it 'returns incidents matching the given status' do
        expect(described_class.by_status('open')).to contain_exactly(open_incident)
        expect(described_class.by_status('resolved')).to contain_exactly(resolved_incident)
      end
    end

    describe '.by_severity' do
      it 'returns incidents matching the given severity' do
        expect(described_class.by_severity('high')).to contain_exactly(investigating_incident)
        expect(described_class.by_severity('critical')).to contain_exactly(resolved_incident)
      end
    end

    describe '.active' do
      it 'returns only open and investigating incidents' do
        expect(described_class.active).to contain_exactly(open_incident, investigating_incident)
        expect(described_class.active).not_to include(resolved_incident, closed_incident)
      end
    end
  end

  describe '#can_transition_to?' do
    it 'allows valid transitions from open' do
      incident = build(:incident, status: 'open')
      expect(incident.can_transition_to?('investigating')).to be true
      expect(incident.can_transition_to?('resolved')).to be true
      expect(incident.can_transition_to?('closed')).to be false
      expect(incident.can_transition_to?('open')).to be false
    end

    it 'allows valid transitions from investigating' do
      incident = build(:incident, :investigating)
      expect(incident.can_transition_to?('resolved')).to be true
      expect(incident.can_transition_to?('open')).to be false
      expect(incident.can_transition_to?('closed')).to be false
    end

    it 'allows valid transitions from resolved' do
      incident = build(:incident, :resolved)
      expect(incident.can_transition_to?('closed')).to be true
      expect(incident.can_transition_to?('open')).to be false
      expect(incident.can_transition_to?('investigating')).to be false
    end

    it 'disallows all transitions from closed' do
      incident = build(:incident, :closed)
      described_class::STATUSES.each do |target|
        expect(incident.can_transition_to?(target)).to be false
      end
    end
  end

  describe 'state transitions' do
    describe '#investigate!' do
      it 'transitions from open to investigating' do
        incident = create(:incident, status: 'open')
        incident.investigate!
        expect(incident.reload.status).to eq('investigating')
      end

      it 'raises InvalidTransitionError from resolved' do
        incident = create(:incident, :resolved)
        expect { incident.investigate! }.to raise_error(
          Incident::InvalidTransitionError,
          "Cannot transition from 'resolved' to 'investigating'"
        )
      end
    end

    describe '#resolve!' do
      it 'transitions from open to resolved and sets resolved_at' do
        incident = create(:incident, status: 'open')
        incident.resolve!
        expect(incident.reload.status).to eq('resolved')
        expect(incident.resolved_at).to be_present
      end

      it 'transitions from investigating to resolved and sets resolved_at' do
        incident = create(:incident, :investigating)
        incident.resolve!
        expect(incident.reload.status).to eq('resolved')
        expect(incident.resolved_at).to be_present
      end

      it 'raises InvalidTransitionError from closed' do
        incident = create(:incident, :closed)
        expect { incident.resolve! }.to raise_error(
          Incident::InvalidTransitionError,
          "Cannot transition from 'closed' to 'resolved'"
        )
      end
    end

    describe '#close!' do
      it 'transitions from resolved to closed and sets closed_at' do
        incident = create(:incident, :resolved)
        incident.close!
        expect(incident.reload.status).to eq('closed')
        expect(incident.closed_at).to be_present
      end

      it 'raises InvalidTransitionError from open' do
        incident = create(:incident, status: 'open')
        expect { incident.close! }.to raise_error(
          Incident::InvalidTransitionError,
          "Cannot transition from 'open' to 'closed'"
        )
      end

      it 'raises InvalidTransitionError from investigating' do
        incident = create(:incident, :investigating)
        expect { incident.close! }.to raise_error(
          Incident::InvalidTransitionError,
          "Cannot transition from 'investigating' to 'closed'"
        )
      end
    end
  end

  describe '#active?' do
    it 'returns true for open and investigating incidents' do
      expect(build(:incident, status: 'open')).to be_active
      expect(build(:incident, :investigating)).to be_active
    end

    it 'returns false for resolved and closed incidents' do
      expect(build(:incident, :resolved)).not_to be_active
      expect(build(:incident, :closed)).not_to be_active
    end
  end

  describe '#has_devin_session?' do
    it 'returns true when devin_session_id is present' do
      expect(build(:incident, :with_devin_session).has_devin_session?).to be true
    end

    it 'returns false when devin_session_id is blank' do
      expect(build(:incident, devin_session_id: nil).has_devin_session?).to be false
    end
  end

  describe '#has_active_devin_session?' do
    it 'returns true when devin_session_id is present and status is running' do
      expect(build(:incident, :with_devin_session).has_active_devin_session?).to be true
    end

    it 'returns false when devin_session_status is not running' do
      expect(build(:incident, :with_finished_devin_session).has_active_devin_session?).to be false
    end

    it 'returns false when devin_session_id is blank' do
      expect(build(:incident, devin_session_id: nil, devin_session_status: 'running').has_active_devin_session?).to be false
    end
  end
end
