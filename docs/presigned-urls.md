# Presigned URLs

A presigned URL lets a machine that holds no access key do one thing: upload
or download one object, until the URL expires. Use them when the machine with
the bytes shouldn't have a key to your bucket, such as a GPU box rendering
images for another service.

1. **The service that owns the bucket** creates the URL with its own key. This
   is a local calculation; kafun isn't contacted.
2. **The worker** gets only the URL and sends a plain HTTP `PUT`. It needs no
   S3 library.
3. **The service** reads the object with its own key.

## Create the URL

```python
import boto3
from botocore.config import Config

s3 = boto3.client(
    "s3",
    endpoint_url="https://objects.example.com",
    region_name="us-east-1",
    aws_access_key_id=KEY_ID,
    aws_secret_access_key=SECRET,
    config=Config(signature_version="s3v4"),  # required, see below
)

url = s3.generate_presigned_url(
    "put_object",
    Params={"Bucket": "results", "Key": "job-42/0.png"},
    ExpiresIn=900,  # seconds; the maximum is 604800 (7 days)
)
```

- **`signature_version="s3v4"` is required.** Without it, boto3 presigns with
  the old SigV2 scheme, which kafun doesn't support. You can tell by looking:
  a good URL contains `X-Amz-Signature`, a SigV2 one contains `AWSAccessKeyId`.
- **`endpoint_url` must be the address the worker will use.** The hostname and
  port are part of the signature, so a URL created for `localhost:8333` fails
  through your reverse proxy, and the other way round. The proxy must pass the
  `Host` header through unchanged.
- **The key needs `write` on the bucket** (`read` is enough for a download
  URL). kafun checks this when the URL is used, not when it is created.

From Elixir, `Kafun.Auth.SigV4.presign/3` does the same job. `aws s3 presign`
only creates download URLs.

## Upload with it

```sh
curl --fail-with-body -T 0.png -H 'Content-Type: image/png' "$URL"
```

```python
import urllib.request

req = urllib.request.Request(
    url, data=png_bytes, method="PUT", headers={"Content-Type": "image/png"}
)
urllib.request.urlopen(req)
```

- **Send a `Content-Type`.** It is stored with the object and sent on every
  download. `curl --data-binary` without one stores
  `application/x-www-form-urlencoded`, and browsers won't show that as an image.
- `Cache-Control` and `x-amz-meta-*` headers are stored too, if sent.

## Limit what the worker can do

By default a URL fixes only the method, the bucket and key, and the expiry. The
worker chooses the headers, and **can upload any size, and can upload again
until the URL expires, replacing the object each time.**

To fix more, add it to `Params`. The worker must then send exactly that header,
or the upload fails with `SignatureDoesNotMatch`:

| `Params` entry | The worker must send | Effect |
|---|---|---|
| `"ContentType": "image/png"` | `Content-Type: image/png` | Only that type is accepted |
| `"ContentLength": 48213` | `Content-Length: 48213` (HTTP clients do this themselves) | Only that exact size is accepted |
| `"CacheControl": "max-age=3600"` | `Cache-Control: max-age=3600` | You choose the caching |
| `"Metadata": {"job": "42"}` | `x-amz-meta-job: 42` | You choose the metadata |
| `"IfNoneMatch": "*"` | `If-None-Match: *` | Write once: a second upload gets `412 PreconditionFailed` |

Tell the worker which headers to send; it can only read their names from the
URL (`X-Amz-SignedHeaders`), not their values.

## Download URLs

```python
url = s3.generate_presigned_url(
    "get_object", Params={"Bucket": "results", "Key": "job-42/0.png"}, ExpiresIn=900
)
```

- Range requests work. `HEAD` doesn't, because the method is part of the
  signature; create a `head_object` URL for that.
- `ResponseContentType`, `ResponseContentDisposition` and the other
  `Response…` parameters are ignored for now. Set the header on the object
  when it is uploaded instead.
- Objects in a public-read bucket don't need a presigned URL at all.

## Large files

Start the multipart upload yourself, give the worker one URL per part, and
complete it yourself:

```python
upload = s3.create_multipart_upload(
    Bucket="results", Key="job-42/video.mp4", ContentType="video/mp4"
)["UploadId"]

part_urls = [
    s3.generate_presigned_url(
        "upload_part",
        Params={"Bucket": "results", "Key": "job-42/video.mp4",
                "UploadId": upload, "PartNumber": n},
        ExpiresIn=3600,
    )
    for n in range(1, part_count + 1)
]

# The worker PUTs each part and sends back the ETag header of each response.

s3.complete_multipart_upload(
    Bucket="results", Key="job-42/video.mp4", UploadId=upload,
    MultipartUpload={"Parts": [
        {"PartNumber": n, "ETag": etag} for n, etag in enumerate(etags, start=1)
    ]},
)
```

Uploads that are never completed are cleaned up after a day
(`KAFUN_GC_ABANDON_AFTER_SEC`).

## Good habits

- **Treat the URL as a password** until it expires. Keep the part after `?` out
  of logs and error messages; reverse proxies often log it.
- **Keep expiry short, but allow for queueing.** The clock starts when the URL
  is created, not when the worker picks up the job. It is checked when the
  upload starts, so a slow upload isn't cut off halfway.
- **There is no way to cancel one URL.** Rotating or revoking the key that
  signed it cancels every URL that key has signed.
- **Give workers their own bucket.** Upload to something like `myapp-incoming`,
  check each file, then move it where it belongs. The signing key then needs
  no more than `write` on that one bucket.

## When it fails

Errors are XML with a `<Code>` and a `<Message>`.

| Response | Cause |
|---|---|
| `400 InvalidRequest`, "authorization mechanism … not supported" | A SigV2 URL. Set `signature_version="s3v4"`. |
| `403 SignatureDoesNotMatch` | Something signed was changed: a different hostname or port, method or key, or a header listed in `X-Amz-SignedHeaders` that is missing or different. Also a wrong secret. |
| `403 AccessDenied`, "expired or is not yet valid" | Expired, created with an expiry over 7 days, or the creating machine's clock is more than 5 minutes fast. |
| `403 AccessDenied`, "insufficient permissions" | The signing key has no `write` (or `read`) grant on the bucket. |
| `403 AccessDenied`, "not authenticated" | The part of the URL after `?` was lost. In a shell, quote the URL: it contains `&`. |
| `403 InvalidAccessKeyId` | The signing key is unknown or revoked. |
| `404 NoSuchBucket` | The bucket doesn't exist. |
| `412 PreconditionFailed` | The URL was write-once and the object already exists. |

## Choosing the file name, or other response headers

A signed link can say how the file is presented. In boto3, to download it under
a name of your choice:

```python
s3.generate_presigned_url("get_object", Params={
    "Bucket": "photos", "Key": "6b31b83d.png",
    "ResponseContentDisposition": 'attachment; filename="cat.png"',
})
```

`ResponseContentType`, `ResponseCacheControl`, `ResponseContentEncoding`,
`ResponseContentLanguage` and `ResponseExpires` work the same way. They are part
of the signature, so nobody can change them afterwards. An unsigned request
can't use them, even on a public bucket: that is `400 InvalidRequest`.
