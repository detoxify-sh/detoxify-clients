package sh.detoxify.client;

import static org.junit.jupiter.api.Assertions.assertEquals;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.ObjectInputStream;
import java.io.ObjectOutputStream;
import java.util.ArrayList;
import java.util.List;
import org.junit.jupiter.api.Test;

class DetoxifyExceptionTest {
  // An exception is Serializable by inheritance, and frameworks that carry one between
  // processes rely on it. With details that were not, writing one threw instead.
  @Test
  void survivesSerializationWithItsDetails() throws Exception {
    List<ErrorDetail> details = new ArrayList<>();
    details.add(new ErrorDetail("text", "Required"));
    DetoxifyException thrown =
        new InvalidRequestException(
            "The request was not valid.", "invalid_request", 400, details, null, null, null);

    ByteArrayOutputStream bytes = new ByteArrayOutputStream();
    try (ObjectOutputStream out = new ObjectOutputStream(bytes)) {
      out.writeObject(thrown);
    }
    DetoxifyException read;
    try (ObjectInputStream in =
        new ObjectInputStream(new ByteArrayInputStream(bytes.toByteArray()))) {
      read = (DetoxifyException) in.readObject();
    }

    assertEquals(InvalidRequestException.class, read.getClass());
    assertEquals("invalid_request", read.getCode());
    assertEquals(Integer.valueOf(400), read.getStatus());
    assertEquals(details, read.getDetails());
  }
}
