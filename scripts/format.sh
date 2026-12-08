#!/usr/bin/env bash
# Formats Swift sources in place with the toolchain's swift-format and .swift-format.
set -euo pipefail
cd "$(dirname "$0")/.."
swift format format --in-place --parallel --recursive Sources Tests Package.swift
