# GHCR Container Image Template

[![Build](https://github.com/manics/ghcr-container-image-template/actions/workflows/build.yml/badge.svg)](https://github.com/manics/ghcr-container-image-template/actions/workflows/build.yml)

A template repository for automatically building and pushing container (Docker) images to [GitHub Container Registry](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry).

To use this repository click `Use this template` and modify [`Dockerfile`](Dockerfile).

## Linting and testing

Either run `prek run --all-files` or `pre-commit` for linting, or delete the `lint` job in [`.github/workflows/build.yml`](.github/workflows/build.yml).
Linters are configured in [`.pre-commit-config.yaml`](.pre-commit-config.yaml).

Either edit the [`ci/test.sh`](ci/test.sh) script to test your image, or delete the `test` job in [`.github/workflows/build.yml`](.github/workflows/build.yml).

## Publishing

[GitHub actions](.github/workflows/build.yml) will build every image for AMD64 and ARM64.

- Every push to `main` is pushed to `ghcr.io/${{ github.repository }}:main`.
- Tags are pushed to `ghcr.io/${{ github.repository }}:TAG`.
- Change the `Docker meta` step if you want all pushes to be tagged `latest`.

## Licence

This repository uses the MIT No Attribution licence.
Feel free to use and relicense as you wish.
