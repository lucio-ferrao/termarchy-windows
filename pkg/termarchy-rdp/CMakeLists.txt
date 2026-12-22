# termarchy-rdp.dll: termarchy_rdp.c com o FreeRDP, o OpenSSL e o libavcodec ligados estaticamente
# (build.ps1 compila-os primeiro e configura isto com o seu prefixo). Só exporta as funções de
# termarchy_rdp.h.
cmake_minimum_required(VERSION 3.21)
project(termarchy-rdp LANGUAGES C)

find_package(FreeRDP-Client CONFIG REQUIRED)

add_library(termarchy-rdp SHARED termarchy_rdp.c)
target_link_libraries(termarchy-rdp PRIVATE freerdp-client)
if(MSVC)
  # o FreeRDP compila-se com FREERDP_EXPORTS mesmo estático; sem ela, os seus cabeçalhos
  # declaram as funções como importadas de uma DLL (__imp_…) que não existe
  target_compile_definitions(termarchy-rdp PRIVATE FREERDP_EXPORTS)
  # o que as bibliotecas estáticas do FFmpeg e do OpenSSL pedem ao Windows
  target_link_libraries(termarchy-rdp PRIVATE ws2_32 crypt32 bcrypt secur32 user32 advapi32 ole32 shlwapi
                                              dbghelp ncrypt)
  target_link_options(termarchy-rdp PRIVATE /OPT:REF /OPT:ICF)
endif()
