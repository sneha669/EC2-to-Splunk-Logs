import json
import base64
import gzip
import os
import urllib.request

def lambda_handler(event, context):
    hec_url = os.environ['SPLUNK_HEC_URL']
    hec_token = os.environ['SPLUNK_HEC_TOKEN']

    compressed_data = base64.b64decode(event['awslogs']['data'])
    uncompressed_data = gzip.decompress(compressed_data)
    logs = json.loads(uncompressed_data)

    headers = {
        'Authorization': f'Splunk {hec_token}',
        'Content-Type': 'application/json'
    }

    for event in logs['logEvents']:
        payload = {
            "event": event['message']
        }
        req = urllib.request.Request(
            hec_url,
            data=json.dumps(payload).encode('utf-8'),
            headers=headers
        )
        urllib.request.urlopen(req)

    return {"status": "success"}
