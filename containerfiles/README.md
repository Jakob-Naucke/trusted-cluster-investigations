# trustee-attester.container
A container running trustee-attester

Build with e.g.: buildah build -f trustee-attester.container -t trustee-attester:latest .

Or with e.g.: buildah build --build-arg COMMIT=v0.11.0 -f trustee-attester.container -t trustee-attester:v0.11.0 .

Or with e.g.: buildah build --build-arg ATTESTERS=snp -f trustee-attester.container -t trustee-attester:latest

Run with e.g.: podman run -it --rm --network host trustee-attester:latest /bin/bash

Within the container run: trustee-attester --url <KBSURL> get-resource --path <resource-path> (can also be added in the "podman run" command)



