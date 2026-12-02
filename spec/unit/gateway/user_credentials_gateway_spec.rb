require "aws-sdk-dynamodb"

describe Gateway::UserCredentialsGateway do
  subject(:gateway) { described_class.new(dynamo_db_client:) }

  let(:dynamo_db_client) do
    Aws::DynamoDB::Client.new(
      stub_responses: true,
    )
  end

  let(:token) do
    "4AzwlHwpNp46ydvLN31bSVpCN3CQbvee050P7aERWXFbgzFJckPfZXqFmcR0GFxT"
  end

  describe "#bearer_token_exists" do
    context "when checking for an existing token last used today" do
      before do
        Timecop.freeze(Time.now)

        dynamo_db_client.stub_responses(:query, {
          items: [
            {
              "UserId" => "user_id",
              "GSI1_PK" => "TOKEN##{token}",
              "ExpiresAt" => (Date.current + 5.years).to_time.to_i,
              "Attributes" => {
                "LastUsedAt" => Date.current.iso8601,
              },
            },
          ],
          count: 1,
        })
      end

      it "returns true" do
        expect(gateway.bearer_token_exists?(token)).to be(true)

        query_request = dynamo_db_client.api_requests.find { |req| req[:operation_name] == :query }
        expect(query_request[:params][:key_condition_expression]).to eq("GSI1_PK = :token")
        expect(query_request[:params][:expression_attribute_values]).to eq({ ":token" => { s: "TOKEN##{token}" } })
      end

      it "does not update the last used at dates" do
        gateway.bearer_token_exists?(token)

        expect(dynamo_db_client.api_requests).not_to include(hash_including(operation_name: :update_item))
      end
    end

    context "when checking for an existing token last used before today" do
      before do
        Timecop.freeze(Time.now)

        dynamo_db_client.stub_responses(:query, {
          items: [
            {
              "UserId" => "user_id",
              "GSI1_PK" => "TOKEN##{token}",
              "Attributes" => {
                "LastUsedAt" => "2012-01-01",
              },
            },
          ],
          count: 1,
        })
      end

      it "returns true" do
        expect(gateway.bearer_token_exists?(token)).to be(true)

        query_request = dynamo_db_client.api_requests.find { |req| req[:operation_name] == :query }
        expect(query_request[:params][:key_condition_expression]).to eq("GSI1_PK = :token")
        expect(query_request[:params][:expression_attribute_values]).to eq({ ":token" => { s: "TOKEN##{token}" } })
      end

      it "updates the last used at dates" do
        gateway.bearer_token_exists?(token)

        expires = (Date.current + 5.years).to_time.to_i

        expect(dynamo_db_client.api_requests.pluck(:operation_name, :params)).to include(
          [:update_item,
           { key: { "UserId" => { s: "user_id" } },
             update_expression: "SET ExpiresAt = :expires_at, #attributes.#last_used_at = :today",
             expression_attribute_names: { "#attributes" => "Attributes", "#last_used_at" => "LastUsedAt" },
             condition_expression: "attribute_exists(UserId)",
             expression_attribute_values: { ":today" => { s: Date.current.iso8601 }, ":expires_at" => { n: expires.to_s } },
             table_name: "test_users_v2_table" }],
          [:update_item,
           { key: { "UserId" => { s: "user_id" }, "Type" => { s: "PROFILE" } },
             update_expression: "SET ExpiresAt = :expires_at",
             condition_expression: "attribute_exists(UserId)",
             expression_attribute_values: { ":expires_at" => { n: expires.to_s } },
             table_name: "test_users_v2_table" }],
        )
      end
    end

    context "when checking for an existing token never used before" do
      before do
        Timecop.freeze(Time.now)

        dynamo_db_client.stub_responses(:query, {
          items: [
            {
              "UserId" => "user_id",
              "GSI1_PK" => "TOKEN##{token}",
            },
          ],
          count: 1,
        })
      end

      it "returns true" do
        expect(gateway.bearer_token_exists?(token)).to be(true)
      end

      it "updates the last used at dates" do
        gateway.bearer_token_exists?(token)

        expect(dynamo_db_client.api_requests.pluck(:operation_name)).to include(
          :update_item,
          :update_item,
        )
      end
    end

    context "when checking for a none existent token" do
      before do
        dynamo_db_client.stub_responses(:query, {
          items: [],
          count: 0,
        })
      end

      it "returns false" do
        expect(gateway.bearer_token_exists?("missing-sub-id")).to be(false)
      end
    end

    context "when checking for an existent token with a missing profile" do
      before do
        dynamo_db_client.stub_responses(:query, {
          items: [
            {
              "UserId" => "user_id",
              "GSI1_PK" => "TOKEN##{token}",
            },
          ],
          count: 1,
        })
        dynamo_db_client.stub_responses(:update_item, "ConditionalCheckFailedException")
      end

      it "returns false" do
        expect(gateway.bearer_token_exists?("missing-sub-id")).to be(false)
      end
    end
  end

  describe "#get_opt_in_users" do
    let(:user_id) do
      "e40c46c3-4636-4a8a-abd7-be72e1a525f6"
    end

    let(:sub_id) do
      "mock-sub-id"
    end

    before do
      dynamo_db_client.stub_responses(:scan, {
        items: [
          {
            "UserId" => "user_id",
            "Type" => "PROFILE",
            "Attributes" => {
              "CreatedAt" => "created_at",
              "EmailAddress" => "encrypted_email_1",
              "OptOut" => false,
            },
            "GSI1_PK" => "ONELOGIN#sub_id_1",
          },
          {
            "UserId" => "user_id_2",
            "Type" => "PROFILE",
            "Attributes" => {
              "CreatedAt" => "created_at",
              "EmailAddress" => "encrypted_email_2",
              "OptOut" => false,
            },
            "GSI1_PK" => "ONELOGIN#sub_id_2",
          },
        ],
        count: 2,
      })
    end

    it "returns data for user who have not opted out" do
      expect(gateway.get_opt_in_users).to eq %w[encrypted_email_1 encrypted_email_2]
    end

    context "when an email missing from the items" do
      let(:query_response) do
        {
          "Items" => [
            {
              "UserId" => { "S" => user_id },
              "OneLoginSub" => { "S" => sub_id },
              "CreatedAt" => { "S" => Time.now.to_s },
              "EmailAddress" => { "S" => "encrypted_email_1" },
              "OptOut" => { "BOOL" => false },
              "BearerToken" => { "S" => "the-bearer-token" },
            },
            {
              "UserId" => { "S" => user_id },
              "OneLoginSub" => { "S" => sub_id },
              "CreatedAt" => { "S" => Time.now.to_s },
              "OptOut" => { "BOOL" => false },
              "BearerToken" => { "S" => "the-bearer-token" },
            },
            {
              "UserId" => { "S" => user_id },
              "OneLoginSub" => { "S" => sub_id },
              "CreatedAt" => { "S" => Time.now.to_s },
              "EmailAddress" => { "S" => "encrypted_email_2" },
              "OptOut" => { "BOOL" => false },
              "BearerToken" => { "S" => "the-bearer-token" },
            },
          ],
          "Count" => 3,
        }.to_json
      end

      before do
        dynamo_db_client.stub_responses(:scan, {
          items: [
            {
              "UserId" => "user_id",
              "Type" => "PROFILE",
              "Attributes" => {
                "CreatedAt" => "created_at",
                "EmailAddress" => "encrypted_email_1",
                "OptOut" => false,
              },
              "GSI1_PK" => "ONELOGIN#sub_id_1",
            },
            {
              "UserId" => "user_id_2",
              "Type" => "PROFILE",
              "Attributes" => {
                "CreatedAt" => "created_at",
                "EmailAddress" => "encrypted_email_2",
                "OptOut" => false,
              },
              "GSI1_PK" => "ONELOGIN#sub_id_2",
            },
            {
              "UserId" => "user_id_3",
              "Type" => "PROFILE",
              "Attributes" => {
                "CreatedAt" => "created_at",
                "OptOut" => false,
              },
              "GSI1_PK" => "ONELOGIN#sub_id_3",
            },
          ],
          count: 2,
        })
      end

      it "returns the emails" do
        expect(gateway.get_opt_in_users).to eq %w[encrypted_email_1 encrypted_email_2]
      end
    end

    context "when email results are paginated" do
      let(:last_evaluated_key) do
        { "UserId" => "user_id_1" }
      end

      before do
        dynamo_db_client.stub_responses(
          :scan,
          {
            items: [
              {
                "UserId" => "user_id_1",
                "Type" => "PROFILE",
                "Attributes" => {
                  "CreatedAt" => "created_at",
                  "EmailAddress" => "encrypted_email_1",
                  "OptOut" => false,
                },
                "GSI1_PK" => "ONELOGIN#sub_id_1",
              },
            ],
            count: 1,
            last_evaluated_key: last_evaluated_key,
          },
          {
            items: [
              {
                "UserId" => "user_id_2",
                "Type" => "PROFILE",
                "Attributes" => {
                  "CreatedAt" => "created_at",
                  "EmailAddress" => "encrypted_email_2",
                  "OptOut" => false,
                },
                "GSI1_PK" => "ONELOGIN#sub_id_2",
              },
            ],
            count: 1,
          },
        )
      end

      it "returns emails from all pages and forwards exclusive_start_key on subsequent scans" do
        expect(gateway.get_opt_in_users).to eq %w[encrypted_email_1 encrypted_email_2]

        scan_requests = dynamo_db_client.api_requests.select { |req| req[:operation_name] == :scan }

        expect(scan_requests.count).to eq(2)
        expect(scan_requests[0][:params][:exclusive_start_key]).to be_nil
        expect(scan_requests[1][:params][:exclusive_start_key]).to eq({ "UserId" => { s: "user_id_1" } })
      end
    end
  end
end
