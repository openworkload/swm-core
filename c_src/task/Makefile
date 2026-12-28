CC=g++
SWM_C_LIB=../lib
CFLAGS=-I${_KERL_ACTIVE_DIR}/usr/include\
       -I${SWM_C_LIB}\
       -Werror\
       -pedantic\
       -Wall\
       -Wextra\
       -Wformat\
       -Wformat-security\
       -O2\
       -g\
       -fstack-protector-strong\
       -U_FORTIFY_SOURCE\
       -D_FORTIFY_SOURCE=2\
       -fPIE\
       -std=c++17\
       -Wno-deprecated-declarations
LDFLAGS=-L${_KERL_ACTIVE_DIR}/usr/lib\
        -pie\
        -Wl,-z,relro\
        -Wl,-z,now
LIBS=-lpthread

SRCS=$(shell echo *.cpp)
OBJS=$(SRCS:.cpp=.o)
TARGET=swm-task

all: $(TARGET)

%.o: %.cpp
	$(CC) -fPIC -c -o $@ $< $(CFLAGS)

$(TARGET): $(OBJS)
	$(CC) -o $@ $^ $(LDFLAGS) $(LIBS)
	objcopy --only-keep-debug $@ $@.debug
	strip --strip-debug $@
	objcopy --add-gnu-debuglink=$@.debug $@

clean:
	rm -f ./*.o $(TARGET) $(TARGET).debug
