CC      = cc
CFLAGS  = -O2 -Wall -Wextra -Werror -I../mtlv
TARGET  = metal-smi

all: $(TARGET)

$(TARGET): metal-smi.c ../mtlv/mtlv_proto.h
	$(CC) $(CFLAGS) -o $@ metal-smi.c

clean:
	rm -f $(TARGET)

.PHONY: all clean
