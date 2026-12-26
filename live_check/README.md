Checks the app's Drime code against the real Drime, with the test key in this repository's secrets.

`run.sh` puts `mobile/lib/drime/` into a small package of its own, because that code needs no Flutter. The check writes only into one new folder, which goes to Drime's trash at the end. The logs are public: it prints counts and yes or no, never names, addresses, hashes or keys.
