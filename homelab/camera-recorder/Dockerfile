FROM bluenviron/mediamtx:1.23.0-ffmpeg@sha256:5eaaa67d61e2202458684c8b7da2c4f91f9536970a69db37858b3044a8b016d0 AS mediamtx

FROM rclone/rclone:1.76.1@sha256:62dae32d3bf7a5d665b6bdb184ae8a154f94a4ef3481de0172d9f25768166134

RUN apk add --no-cache bash=~5.3 ffmpeg=~9.1

COPY --from=mediamtx /mediamtx /usr/local/bin/mediamtx
COPY cameras.sh recorder.sh live_picture.sh /usr/local/bin/
COPY mediamtx.yml /etc/mediamtx.yml

EXPOSE 21/tcp
EXPOSE 8554/tcp
EXPOSE 30000-30009/tcp

ENTRYPOINT ["/bin/bash", "/usr/local/bin/cameras.sh"]
