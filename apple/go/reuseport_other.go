//go:build !darwin

package main

// Linux value; Go's syscall package only defines SO_REUSEPORT on darwin.
// Host-verification builds run on Linux, the shipped build is iOS.
const soReusePort = 15
