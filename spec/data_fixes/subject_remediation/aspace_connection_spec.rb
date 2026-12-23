# frozen_string_literal: true

require_relative '../../../data_fixes/subject_remediation/lcsh_reconciliation/aspace_connection'

RSpec.describe ASpaceConnection do
  around do |example|
    saved = ENV.fetch('LCSH_ENVIRONMENT', nil)
    example.run
  ensure
    saved.nil? ? ENV.delete('LCSH_ENVIRONMENT') : ENV['LCSH_ENVIRONMENT'] = saved
  end

  describe '.environment' do
    it 'reads staging' do
      ENV['LCSH_ENVIRONMENT'] = 'staging'
      expect(described_class.environment).to eq(:staging)
    end

    it 'reads production, ignoring case and whitespace' do
      ENV['LCSH_ENVIRONMENT'] = ' Production '
      expect(described_class.environment).to eq(:production)
    end

    it 'refuses to guess when unset' do
      ENV.delete('LCSH_ENVIRONMENT')
      expect { described_class.environment }.to raise_error(described_class::WrongEnvironment, /LCSH_ENVIRONMENT/)
    end

    it 'refuses anything else' do
      ENV['LCSH_ENVIRONMENT'] = 'prod'
      expect { described_class.environment }.to raise_error(described_class::WrongEnvironment)
    end
  end

  describe '.verify_staging!' do
    it 'accepts the staging host' do
      expect { described_class.verify_staging!('https://aspace-staging.princeton.edu/staff/api') }.not_to raise_error
    end

    it 'refuses the production host' do
      expect { described_class.verify_staging!('https://aspace.princeton.edu/staff/api') }
        .to raise_error(described_class::WrongEnvironment)
    end
  end

  describe '.verify_personal_account!' do
    it 'refuses the alma_admin service account' do
      expect { described_class.verify_personal_account!('alma_admin') }
        .to raise_error(described_class::WrongEnvironment, /service account/)
    end

    it 'refuses admin, whatever the case' do
      expect { described_class.verify_personal_account!(' Admin ') }.to raise_error(described_class::WrongEnvironment)
    end

    it 'refuses an unset user' do
      expect { described_class.verify_personal_account!(nil) }.to raise_error(described_class::WrongEnvironment)
    end

    it 'accepts a personal account' do
      expect { described_class.verify_personal_account!('heberlei') }.not_to raise_error
    end
  end

  describe '.verify_production!' do
    it 'accepts the production host' do
      expect { described_class.verify_production!('https://aspace.princeton.edu/staff/api') }.not_to raise_error
    end

    it 'refuses the staging host' do
      expect { described_class.verify_production!('https://aspace-staging.princeton.edu/staff/api') }
        .to raise_error(described_class::WrongEnvironment, /staging/)
    end

    it 'refuses when no URL is set' do
      expect { described_class.verify_production!(nil) }.to raise_error(described_class::WrongEnvironment)
    end
  end
end
