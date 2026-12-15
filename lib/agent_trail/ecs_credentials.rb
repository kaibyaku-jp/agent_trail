# frozen_string_literal: true

require "json"
require "net/http"

module AgentTrail
  # Credentials for BigQuery from Workload Identity Federation on AWS ECS and
  # Fargate, without a service account key:
  #
  #   AgentTrail.configure do |c|
  #     c.credentials = AgentTrail::EcsCredentials.load("config/gcp-wif.json")
  #   end
  #
  # The file is the credential configuration that
  # `gcloud iam workload-identity-pools create-cred-config --aws` writes; it
  # holds no secret. googleauth signs its token request with AWS credentials it
  # reads from the AWS_ACCESS_KEY_ID environment variables or the EC2 instance
  # metadata server only, so on ECS it finds none. These credentials read the
  # task role's from the container credentials endpoint instead, as the AWS
  # SDKs do, which also covers EKS Pod Identity. With the AWS_ACCESS_KEY_ID
  # environment variables set, or outside a container, googleauth's own lookup
  # runs as before.
  module EcsCredentials
    ECS_HOST = "http://169.254.170.2"

    class Error < AgentTrail::Error; end

    module_function

    # Returns googleauth's AWS credentials for the credential configuration at
    # path, taught to read the container credentials endpoint.
    def load(path = ENV.fetch("GOOGLE_APPLICATION_CREDENTIALS"))
      require "googleauth"
      require "google/cloud/bigquery"
      credentials = File.open(path) do |io|
        Google::Auth::ExternalAccount::Credentials.make_creds(json_key_io: io, scope: Google::Cloud::Bigquery::Credentials::SCOPE)
      end
      unless credentials.is_a?(Google::Auth::ExternalAccount::AwsCredentials)
        raise Error, "#{path} is not a Workload Identity Federation configuration for AWS"
      end

      credentials.extend(ContainerSource)
    end

    # The task role's credentials, or nil outside a container.
    def container_credentials(env = ENV)
      uri = container_uri(env) or return nil
      request = Net::HTTP::Get.new(uri)
      token = authorization_token(env)
      request["Authorization"] = token if token
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 2, read_timeout: 5) do |http|
        http.request(request)
      end
      raise Error, "container credentials endpoint answered #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      body = JSON.parse(response.body)
      {access_key_id: body.fetch("AccessKeyId"), secret_access_key: body.fetch("SecretAccessKey"), session_token: body["Token"]}
    end

    def container_uri(env)
      if (relative = env["AWS_CONTAINER_CREDENTIALS_RELATIVE_URI"].to_s) != ""
        URI(ECS_HOST + relative)
      elsif (full = env["AWS_CONTAINER_CREDENTIALS_FULL_URI"].to_s) != ""
        URI(full)
      end
    end

    def authorization_token(env)
      file = env["AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE"].to_s
      return File.read(file).strip if file != ""

      env["AWS_CONTAINER_AUTHORIZATION_TOKEN"]
    end

    # Overrides googleauth's lookup, in AwsCredentials#fetch_security_credentials
    # (googleauth 1.17), for these credentials only.
    module ContainerSource
      private

      def fetch_security_credentials
        return super if ENV["AWS_ACCESS_KEY_ID"] && ENV["AWS_SECRET_ACCESS_KEY"]

        EcsCredentials.container_credentials || super
      end
    end
  end
end
