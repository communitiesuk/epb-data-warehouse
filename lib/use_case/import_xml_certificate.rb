module UseCase
  class ImportXmlCertificate
    include Helper::MetaDataRule

    class UnimportableAssessment < RuntimeError; end
    class MissingRegistrationDate < StandardError; end

    def initialize(import_certificate_data_use_case:, assessment_attribute_gateway:, certificate_gateway:, recovery_list_gateway:, assessments_country_id_gateway:, logger: nil)
      @import_certificate_data_use_case = import_certificate_data_use_case
      @assessment_attribute_gateway = assessment_attribute_gateway
      @certificate_gateway = certificate_gateway
      @recovery_list_gateway = recovery_list_gateway
      @assessments_country_id_gateway = assessments_country_id_gateway
      @logger = logger
    end

    def execute(assessment_id, queue_name:)
      xml = nil
      meta_data = nil

      fetch_error = nil

      Helper::Stopwatch.log_elapsed_time @logger, "combined API fetches for #{assessment_id}" do
        Async annotation: "API fetches" do |task|
          task.async annotation: "fetch XML" do
            xml = Helper::Stopwatch.log_elapsed_time @logger, "XML for #{assessment_id} fetched" do
              @certificate_gateway.fetch(assessment_id)
            end
          rescue StandardError => e
            fetch_error = e
            task.stop
          end

          task.async annotation: "fetch metadata" do
            meta_data = Helper::Stopwatch.log_elapsed_time @logger, "metadata for #{assessment_id} fetched" do
              @certificate_gateway.fetch_meta_data(assessment_id)
            end
          rescue StandardError => e
            fetch_error = e
            task.stop
          end
        end
      end

      raise UnimportableAssessment if fetch_error.is_a?(Errors::AssessmentGone)
      raise fetch_error if fetch_error
      raise StandardError if xml.nil? || meta_data.nil?
      raise UnimportableAssessment if should_exclude?(meta_data:)
      raise UnimportableAssessment if is_cancelled?(meta_data:)

      parse = UseCase::ParseXmlCertificate.new

      certificate = parse.execute(xml:,
                                  schema_type: meta_data[:schemaType],
                                  assessment_id:)
      raise UnimportableAssessment if certificate.nil?
      raise UnimportableAssessment if meta_data[:greenDeal] == true

      if certificate["registration_date"].blank?
        raise MissingRegistrationDate,
              "Parsed certificate #{assessment_id} has no registration_date " \
              "(schema_type: #{meta_data[:schemaType].inspect}, type_of_assessment: #{meta_data[:typeOfAssessment].inspect}, " \
              "parsed keys: #{certificate.keys.length})"
      end

      if @assessment_attribute_gateway.assessment_exists(assessment_id)
        Helper::Stopwatch.log_elapsed_time @logger, "deleted EAV attributes for assessment #{assessment_id}" do
          @assessment_attribute_gateway.delete_attributes_by_assessment(assessment_id)
        end
      end

      certificate["assessment_address_id"] = meta_data[:assessmentAddressId]
      certificate["created_at"] = Helper::DateTime.convert_atom_to_db_datetime(meta_data[:createdAt]) if meta_data[:createdAt]
      certificate["schema_type"] = meta_data[:schemaType]
      certificate["assessment_type"] = meta_data[:typeOfAssessment]
      certificate["hashed_assessment_id"] = meta_data[:hashedAssessmentId] if meta_data[:hashedAssessmentId]
      certificate["opt_out"] = meta_data[:optOut]

      country_id = meta_data[:countryId]
      Helper::Stopwatch.log_elapsed_time @logger, "imported parsed assessment data for assessment #{assessment_id}" do
        @import_certificate_data_use_case.execute(assessment_id:, certificate_data: certificate, country_id:)
        @assessments_country_id_gateway.insert(assessment_id:, country_id:) unless country_id.nil?
      end

      clear_from_recovery_list assessment_id, queue_name
    rescue UnimportableAssessment
      clear_from_recovery_list assessment_id, queue_name
    rescue StandardError => e
      report_to_sentry(e) if is_on_last_attempt(assessment_id, queue_name)
      @logger.error "Error of type #{e.class} when importing RRN #{assessment_id}: '#{e.message}'" if @logger.respond_to?(:error)
      register_attempt_to_recovery_list assessment_id, queue_name unless e.is_a?(Errors::ConnectionApiError)
    end

  private

    def clear_from_recovery_list(assessment_id, queue_name)
      @recovery_list_gateway.clear_assessment payload: assessment_id, queue: queue_name
    end

    def register_attempt_to_recovery_list(assessment_id, queue_name)
      @recovery_list_gateway.register_attempt(payload: assessment_id, queue: queue_name)
    end

    def is_on_last_attempt(assessment_id, queue_name)
      @recovery_list_gateway.retries_left(payload: assessment_id, queue: queue_name) == 1
    end
  end
end
