@echo off
title FLOP Testnet Miner - Stop
wsl -d flop-miner --cd ~ -- bash -lc "./flop-testnet-miner.sh down"
echo.
echo Testnet miner and its tunnel stopped.
pause
