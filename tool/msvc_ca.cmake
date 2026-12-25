# Windows host tests only. MSVC rejects individual string literals over 16 KiB.
# Convert the CA file read by ech_http into consecutive small appends. The SDK,
# public roots, CA choice and TLS implementation stay unmodified.
if(CMAKE_PROJECT_NAME STREQUAL "ech_http" AND WIN32 AND CMAKE_HOST_WIN32
   AND CMAKE_CXX_COMPILER_ID STREQUAL "MSVC" AND NOT CMAKE_CROSSCOMPILING AND NOT ANDROID)
  function(kazumi_host_ca)
    set(header "${CMAKE_CURRENT_BINARY_DIR}/ca_bundle.h")
    file(READ "${CMAKE_CURRENT_SOURCE_DIR}/cacert.pem" pem)
    string(REPLACE "\r\n" "\n" pem "${pem}")
    if(pem MATCHES [=[\)KZ_PEM"]=])
      message(FATAL_ERROR "Unexpected raw string delimiter in PEM")
    endif()
    set(data [=[#pragma once
#include <string>
inline const std::string &eh_ca_bundle() {
  static const std::string roots = [] {
    std::string out;
]=])
    string(LENGTH "${pem}" length)
    set(i 0)
    while(i LESS length)
      string(SUBSTRING "${pem}" ${i} 8192 chunk)
      string(APPEND data "    out.append(R\"KZ_PEM(${chunk})KZ_PEM\");\n")
      math(EXPR i "${i} + 8192")
    endwhile()
    string(APPEND data [=[    return out;
  }();
  return roots;
}
]=])
    file(WRITE "${header}" "${data}")
    target_compile_options(ech_http PRIVATE /utf-8)
  endfunction()
  cmake_language(DEFER CALL kazumi_host_ca)
endif()
