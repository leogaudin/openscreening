# Set up your storage

OpenScreening needs a bucket that it can write to and that everyone can read from, at an https address. Films are
encrypted, so readable by everyone does not mean watchable by everyone.

Use a new bucket only for films, and a key that only opens that bucket.

## Cloudflare R2

The easiest to start with: the first 10 GB are free, more costs $0.0185 per GB a month from January 2027, and views cost
nothing ([prices](https://developers.cloudflare.com/r2/pricing/)). A 90-minute film in 1080p takes about 8 GB.

1. In the Cloudflare dashboard, open **R2** and create a bucket.
2. In the bucket's settings, connect a **custom domain**, for example `films.example.com`. This is the public address.
   The `r2.dev` address also works for a try, but Cloudflare limits its speed.
3. Create an **API token** with *Object Read & Write* on this bucket. Cloudflare then shows the address of the storage,
   an access key and a secret key.

## Amazon S3

1. Create a bucket. Turn off *Block all public access* for it.
2. Under **Permissions**, add this bucket policy with your bucket's name:

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Effect": "Allow",
       "Principal": "*",
       "Action": "s3:GetObject",
       "Resource": "arn:aws:s3:::YOUR-BUCKET/*"
     }]
   }
   ```

3. Create a user that may only use this bucket, and an access key for it:

   ```json
   {
     "Version": "2012-10-17",
     "Statement": [
       { "Effect": "Allow", "Action": ["s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload"], "Resource": "arn:aws:s3:::YOUR-BUCKET/*" },
       { "Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::YOUR-BUCKET" }
     ]
   }
   ```

4. For a bucket in `eu-west-3`, the address of the storage is `https://s3.eu-west-3.amazonaws.com` and the public
   address is `https://YOUR-BUCKET.s3.eu-west-3.amazonaws.com`.

Amazon charges for what viewers download. A film watched a thousand times can cost more than its storage.

## Backblaze B2

1. Create a **public** bucket. Its page shows the *endpoint*, for example `s3.eu-central-003.backblazeb2.com`.
2. The address of the storage is `https://` and that endpoint. The public address is the same with the bucket's name in
   front: `https://YOUR-BUCKET.s3.eu-central-003.backblazeb2.com`.
3. Create an **application key** that can read and write this bucket only.

## Your own server

Any storage with the S3 protocol works, for example [Garage](https://garagehq.deuxfleurs.fr). The public address must
use https and answer requests for part of a file, as every common web server does.

## If the test fails

| Message | Usual reason |
|---|---|
| The storage did not accept the access key | A character is missing from a key, or the region is wrong |
| The access key may not write to this bucket | The key is read-only, or is for another bucket |
| Viewers can't reach it at the public address | The bucket is still private, or the domain is not connected yet |
