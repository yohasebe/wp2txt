FROM ruby:4.0.10-alpine3.23

# Link the GHCR package to the source repository
LABEL org.opencontainers.image.source="https://github.com/yohasebe/wp2txt"

WORKDIR /wp2txt
COPY . ./
RUN rm -f Gemfile.lock

# Install dependencies (git is required by gemspec's `git ls-files`).
# The repository's .gitignore is copied in deliberately: `git add -A` must
# honour it so the file list here matches a local `gem build` — without it,
# ignored material (private notes, scratch files) would land in the image.
# The throwaway .git is removed afterwards: it holds a blob copy of every
# added file and is dead weight in the published image.
RUN apk update && \
    apk upgrade && \
    apk add --no-cache \
      linux-headers libxml2-dev make gcc libc-dev bash \
      sqlite-dev git && \
    apk add --no-cache -t .build-packages \
      build-base curl-dev wget && \
    git init && git add -A && \
    bundle install -j4 && \
    rm -rf /wp2txt/.git && \
    apk del .build-packages

# lbzip2 is not available as an Alpine package; build from source
RUN apk add --no-cache build-base wget && \
    wget https://github.com/kjn/lbzip2/releases/download/v2.5/lbzip2-2.5.tar.gz -O lbzip2.tar.gz && \
    tar -xf lbzip2.tar.gz && cd lbzip2-2.5 && \
    ./configure && make && make install && \
    cd .. && rm -rf lbzip2* && \
    apk del build-base wget

WORKDIR /
ENV PATH=/wp2txt/bin:$PATH
CMD ["bash"]
