# O triplet do vcpkg da termarchy-rdp.dll: tudo estático e com a biblioteca C estática, como a DLL,
# para que nada dependa do redistribuível do Visual C++; o FFmpeg em DLLs, ao lado da DLL, porque é
# LGPL e assim pode ser trocado.
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE static)
set(VCPKG_LIBRARY_LINKAGE static)
if(PORT STREQUAL "ffmpeg")
  set(VCPKG_LIBRARY_LINKAGE dynamic)
endif()
