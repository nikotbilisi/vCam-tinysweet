CC      ?= cc
CFLAGS  ?= -std=c11 -O2 -Wall -Wextra -Werror

.PHONY: test clean

test: test_vcam_abi
	./test_vcam_abi

test_vcam_abi: test_vcam_abi.c ../include/vcam_abi.h
	$(CC) $(CFLAGS) -I../include -o $@ test_vcam_abi.c -lm

clean:
	rm -f test_vcam_abi
