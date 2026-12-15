# frozen_string_literal: true

require "cgi"
require "tempfile"
require "webrick"

RSpec.describe AgentTrail::EcsCredentials do
  # The variables these specs set, cleared around each one.
  let(:env_keys) do
    %w[
      AWS_CONTAINER_CREDENTIALS_RELATIVE_URI AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_AUTHORIZATION_TOKEN
      AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_REGION AWS_DEFAULT_REGION
    ]
  end

  # What `gcloud iam workload-identity-pools create-cred-config --aws` writes.
  let(:aws_config) do
    {
      type: "external_account",
      audience: "//iam.googleapis.com/projects/123/locations/global/workloadIdentityPools/pool/providers/aws",
      subject_token_type: "urn:ietf:params:aws:token-type:aws4_request",
      token_url: "https://sts.googleapis.com/v1/token",
      credential_source: {
        environment_id: "aws1",
        region_url: "http://169.254.169.254/latest/meta-data/placement/availability-zone",
        url: "http://169.254.169.254/latest/meta-data/iam/security-credentials",
        regional_cred_verification_url: "https://sts.{region}.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15"
      }
    }
  end

  def config_file(config)
    Tempfile.create(["wif", ".json"]) do |file|
      file.write(JSON.generate(config))
      file.flush
      yield file.path
    end
  end

  # A stand-in for the container credentials endpoint; records the
  # Authorization header of each request.
  let(:requests) { [] }
  let(:endpoint) do
    server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: 0, Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    server.mount_proc("/creds") do |req, res|
      requests << req["Authorization"]
      res["Content-Type"] = "application/json"
      res.body = JSON.generate(AccessKeyId: "ASIATASKROLE", SecretAccessKey: "secret", Token: "session",
        Expiration: "2026-12-15T12:00:00Z")
    end
    Thread.new { server.start }
    server
  end
  let(:full_uri) { "http://127.0.0.1:#{endpoint.config[:Port]}/creds" }

  around do |example|
    saved = ENV.to_h.slice(*env_keys)
    env_keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    env_keys.each { |key| ENV.delete(key) }
    ENV.update(saved)
  end

  after { endpoint.shutdown }

  def security_credentials(credentials) = credentials.send(:fetch_security_credentials)

  it "signs the token request with the task role's credentials from the container endpoint" do
    ENV["AWS_REGION"] = "ap-northeast-1"
    ENV["AWS_CONTAINER_CREDENTIALS_FULL_URI"] = full_uri
    ENV["AWS_CONTAINER_AUTHORIZATION_TOKEN"] = "pod-token"
    credentials = config_file(aws_config) { |path| described_class.load(path) }

    token = JSON.parse(CGI.unescape(credentials.retrieve_subject_token!))
    headers = token["headers"].to_h { |h| [h["key"], h["value"]] }

    expect(token["url"]).to eq("https://sts.ap-northeast-1.amazonaws.com?Action=GetCallerIdentity&Version=2011-06-15")
    expect(headers["Authorization"]).to include("Credential=ASIATASKROLE/")
    expect(headers["x-amz-security-token"]).to eq("session")
    expect(headers["x-goog-cloud-target-resource"]).to eq(aws_config[:audience])
    expect(requests).to eq(["pod-token"])
  end

  it "reads the authorization token from its file" do
    ENV["AWS_CONTAINER_CREDENTIALS_FULL_URI"] = full_uri
    Tempfile.create("token") do |file|
      file.write("file-token\n")
      file.flush
      ENV["AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE"] = file.path
      described_class.container_credentials
    end

    expect(requests).to eq(["file-token"])
  end

  it "resolves the relative URI ECS sets against the ECS endpoint" do
    uri = described_class.container_uri("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" => "/v2/credentials/abc")
    expect(uri.to_s).to eq("http://169.254.170.2/v2/credentials/abc")
  end

  it "reads an IPv6 endpoint, as EKS Pod Identity sets on IPv6 clusters" do
    server = WEBrick::HTTPServer.new(BindAddress: "::1", Port: 0, Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
    server.mount_proc("/creds") do |_req, res|
      res.body = JSON.generate(AccessKeyId: "ASIAPOD", SecretAccessKey: "secret", Token: "session")
    end
    Thread.new { server.start }

    credentials = described_class.container_credentials(
      "AWS_CONTAINER_CREDENTIALS_FULL_URI" => "http://[::1]:#{server.config[:Port]}/creds"
    )
    expect(credentials).to include(access_key_id: "ASIAPOD")
  ensure
    server&.shutdown
  end

  it "sends the token over plain http only to loopback, ECS or EKS addresses, as the AWS SDKs do" do
    %w[http://169.254.170.23/creds http://[fd00:ec2::23]/creds https://creds.example.com/x].each do |uri|
      expect(described_class.container_uri("AWS_CONTAINER_CREDENTIALS_FULL_URI" => uri).to_s).to eq(uri)
    end
    ["http://203.0.113.5/creds", "ftp://127.0.0.1/creds", "http://[::ffff:203.0.113.5]/x"].each do |uri|
      expect { described_class.container_uri("AWS_CONTAINER_CREDENTIALS_FULL_URI" => uri) }
        .to raise_error(described_class::Error, /must use https/)
    end
  end

  it "keeps a relative URI on the ECS host" do
    expect { described_class.container_uri("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI" => "@evil.example/x") }
      .to raise_error(described_class::Error, /starting with/)
  end

  it "leaves the AWS_ACCESS_KEY_ID environment variables to googleauth" do
    ENV["AWS_CONTAINER_CREDENTIALS_FULL_URI"] = full_uri
    ENV["AWS_ACCESS_KEY_ID"] = "AKIAENV"
    ENV["AWS_SECRET_ACCESS_KEY"] = "env-secret"
    credentials = config_file(aws_config) { |path| described_class.load(path) }

    expect(security_credentials(credentials)).to include(access_key_id: "AKIAENV")
    expect(requests).to be_empty
  end

  it "has nothing to add outside a container" do
    expect(described_class.container_credentials).to be_nil
  end

  it "raises when the endpoint refuses" do
    ENV["AWS_CONTAINER_CREDENTIALS_FULL_URI"] = full_uri.sub("/creds", "/missing")
    expect { described_class.container_credentials }.to raise_error(described_class::Error, /answered 404/)
  end

  it "accepts only a configuration for AWS" do
    oidc = aws_config.merge(subject_token_type: "urn:ietf:params:oauth:token-type:jwt", credential_source: {file: "/tmp/token"})
    config_file(oidc) do |path|
      expect { described_class.load(path) }.to raise_error(described_class::Error, /not a Workload Identity Federation configuration for AWS/)
    end
  end
end
