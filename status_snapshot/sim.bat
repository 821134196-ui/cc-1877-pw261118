@echo off
rem Windows 仿真:Icarus Verilog(无需 Docker / WSL)
rem 期望输出末尾出现 "TEST PASSED"
iverilog -g2005 -o tb_status_snapshot.vvp rtl\status_snapshot.v tb\tb_status_snapshot.v
if errorlevel 1 exit /b 1
vvp tb_status_snapshot.vvp
