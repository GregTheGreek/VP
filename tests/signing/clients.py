import os
import sys
import time

if sys.argv[1] == "gcp":
    from google.cloud import storage
    from google.oauth2.credentials import Credentials

    client = storage.Client(project="vp-signing", credentials=Credentials(os.environ["CLOUDSDK_AUTH_ACCESS_TOKEN"]))
    assert [bucket.name for bucket in client.list_buckets()] == ["vp-signing-bucket"]
elif sys.argv[1] == "azure":
    from azure.core.credentials import AccessToken
    from azure.core.pipeline import Pipeline
    from azure.core.pipeline.policies import BearerTokenCredentialPolicy
    from azure.core.pipeline.transport import RequestsTransport
    from azure.core.rest import HttpRequest

    class Credential:
        def get_token(self, *scopes, **kwargs):
            return AccessToken(os.environ["AZURE_ACCESS_TOKEN"], int(time.time()) + 3600)

    with Pipeline(transport=RequestsTransport(), policies=[BearerTokenCredentialPolicy(Credential(), "https://management.azure.com/.default")]) as client:
        response = client.run(HttpRequest("GET", "https://management.azure.com/subscriptions?api-version=2022-12-01"))
        assert response.http_response.json()["value"][0]["subscriptionId"] == "vp-signing"
print("sdk-ok")
