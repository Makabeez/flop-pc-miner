@echo off
title FLOP Testnet Miner
rem Starts the Testnet miner (sponsors it first if needed, only while the sponsor is open), then follows the worker log.
rem Closing this window does NOT stop the miner: use "FLOP Testnet - Stop".
wsl -d flop-miner --cd ~ -- bash -lc "./flop-testnet-miner.sh start && ./flop-testnet-miner.sh logs; exec bash"
