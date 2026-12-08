FROM scratch
ARG TARGETARCH
COPY --chmod=0555 fusion-remote-helper-linux-${TARGETARCH} /fusion-remote-helper
COPY --chown=65532:65532 --chmod=0700 run/fusion-helper /run/fusion-helper
USER 65532:65532
ENV GODEBUG=containermaxprocs=0
ENTRYPOINT ["/fusion-remote-helper"]
CMD ["--idle"]
