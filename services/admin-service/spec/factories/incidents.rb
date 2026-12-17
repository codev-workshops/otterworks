FactoryBot.define do
  factory :incident do
    title { Faker::Lorem.sentence(word_count: 5) }
    description { Faker::Lorem.paragraph }
    severity { 'medium' }
    status { 'open' }
    affected_service { 'file-service' }
    reporter_id { SecureRandom.uuid }

    trait :investigating do
      status { 'investigating' }
    end

    trait :resolved do
      status { 'resolved' }
      resolved_at { Time.current }
    end

    trait :closed do
      status { 'closed' }
      resolved_at { 1.hour.ago }
      closed_at { Time.current }
    end

    trait :critical do
      severity { 'critical' }
    end

    trait :with_devin_session do
      sequence(:devin_session_id) { |n| "devin-sess-#{n}" }
      devin_session_url { "https://app.devin.ai/sessions/#{devin_session_id}" }
      devin_session_status { 'running' }
    end

    trait :with_finished_devin_session do
      sequence(:devin_session_id) { |n| "devin-sess-finished-#{n}" }
      devin_session_url { "https://app.devin.ai/sessions/#{devin_session_id}" }
      devin_session_status { 'finished' }
    end
  end
end
