# termarchy-rdp.dll: termarchy_rdp.c com o FreeRDP, o OpenSSL e o libavcodec ligados estaticamente
# (build.ps1 compila-os primeiro e configura isto com o seu prefixo). Só exporta as funções de
# termarchy_rdp.h.
cmake_minimum_required(VERSION 3.21)
project(termarchy-rdp LANGUAGES C)

find_package(FreeRDP-Client CONFIG REQUIRED)

add_library(termarchy-rdp SHARED termarchy_rdp.c)
target_link_libraries(termarchy-rdp PRIVATE freerdp-client)
if(MSVC)
  # o que as bibliotecas estáticas do FFmpeg e do OpenSSL pedem ao Windows
  target_link_libraries(termarchy-rdp PRIVATE ws2_32 crypt32 bcrypt secur32 user32 advapi32 ole32 shlwapi
                                              dbghelp ncrypt)
  target_link_options(termarchy-rdp PRIVATE /OPT:REF /OPT:ICF)
endif()
