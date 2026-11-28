NASM ?= nasm
LD   ?= ld

snake: snake.o
	$(LD) -o snake snake.o

snake.o: snake.asm
	$(NASM) -f elf64 snake.asm -o snake.o

clean:
	rm -f snake snake.o

.PHONY: clean
