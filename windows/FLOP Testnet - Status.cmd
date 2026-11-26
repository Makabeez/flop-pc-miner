@echo off
title FLOP Testnet Miner - Status
wsl -d flop-miner --cd ~ -- bash -lc "./flop-testnet-miner.sh status"
pause
