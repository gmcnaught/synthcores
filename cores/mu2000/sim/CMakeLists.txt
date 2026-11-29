# MU2000 Verilator benches.
#   cmake -S cores/mu2000/sim -B cores/mu2000/out/sim -G Ninja -DCMAKE_BUILD_TYPE=Release
#   ninja -C cores/mu2000/out/sim
cmake_minimum_required(VERSION 3.23)
project(mu2000_sim LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)   # verilated.cpp (5.048) does not build as C++23 with libc++
set(CMAKE_CXX_STANDARD_REQUIRED ON)
find_package(verilator REQUIRED HINTS $ENV{VERILATOR_ROOT})

set(HDL "${CMAKE_CURRENT_SOURCE_DIR}/../hdl")
set(REF "${CMAKE_CURRENT_SOURCE_DIR}/../ref/swp30")
set(VFLAGS -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-BLKSEQ -O3 --x-assign unique --x-initial unique)
set(REF_SRC "${REF}/swp30.cpp" "${REF}/swp30_ref_glue.cpp")
# S-MU2000's code relies on two's complement wrap of s32 sums; the reference wraps, as the HDL
set_source_files_properties(${REF_SRC} PROPERTIES COMPILE_OPTIONS "-fwrapv")

# the reference alone on a stimulus
add_executable(swp30_replay swp30_replay.cpp ${REF_SRC})
target_include_directories(swp30_replay PRIVATE "${REF}")

# SWP30 AWM2 + mixer against the reference (milestone Y3)
add_executable(swp30_bench swp30_bench.cpp ${REF_SRC})
target_include_directories(swp30_bench PRIVATE "${REF}")
verilate(swp30_bench SOURCES "${HDL}/swp30/swp30_pkg.sv" "${HDL}/swp30/swp30_meg.sv" "${HDL}/swp30/swp30.sv"
         INCLUDE_DIRS "${HDL}/swp30" TOP_MODULE swp30 PREFIX Vswp30 VERILATOR_ARGS ${VFLAGS} --public-flat-rw)

# the same with the MEG step trace (--megtrace N +megfrom=N)
add_executable(swp30_bench_trace swp30_bench.cpp ${REF_SRC})
target_include_directories(swp30_bench_trace PRIVATE "${REF}")
verilate(swp30_bench_trace SOURCES "${HDL}/swp30/swp30_pkg.sv" "${HDL}/swp30/swp30_meg.sv" "${HDL}/swp30/swp30.sv"
         INCLUDE_DIRS "${HDL}/swp30" TOP_MODULE swp30 PREFIX Vswp30 VERILATOR_ARGS ${VFLAGS} --public-flat-rw +define+MEG_TRACE)

# the MU2000's two SWP30 chips on one datapath (NCHIP = 2) against a firmware log (milestone Y3)
add_executable(swp30_pair_bench swp30_pair_bench.cpp ${REF_SRC})
target_include_directories(swp30_pair_bench PRIVATE "${REF}")
verilate(swp30_pair_bench SOURCES "${HDL}/swp30/swp30_pkg.sv" "${HDL}/swp30/swp30_meg.sv" "${HDL}/swp30/swp30.sv"
         INCLUDE_DIRS "${HDL}/swp30" TOP_MODULE swp30 PREFIX Vswp30_pair VERILATOR_ARGS ${VFLAGS} -GNCHIP=2)
